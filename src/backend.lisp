(in-package #:event-backend-libuv)

;;; #31: handle entries live on their LIBUV-LOOP (CALLBACKS / CLOSING
;;; tables), never in process-global tables. A loop is driven by one thread
;;; at a time; every uv_run goes through %UV-RUN, which binds *UV-LOOP*, so a
;;; libuv callback finds its loop's tables in its own thread's binding. No
;;; lock, nothing shared between loops on different threads.

(defvar *uv-loop* nil
  "The LIBUV-LOOP whose uv_run is on this thread's stack (bound by %UV-RUN).")

(defun %addr (ptr) (pointer-address ptr))

(defun %uv-run (loop ptr mode)
  "uv_run LOOP's PTR in MODE with *UV-LOOP* bound, for the callbacks. A
serious condition a callback kept (%KEEPING-ESCAPES) is signalled here, once
uv_run has returned (#52)."
  (prog1 (let ((*uv-loop* loop))
           (uv-run ptr mode))
    (let ((escaped (shiftf (libuv-loop-escaped loop) nil)))
      (when escaped
        (error escaped)))))

(defun %keep-escape (condition)
  "Keep CONDITION, which escaped a callback, for %UV-RUN to signal, and stop
the loop so uv_run returns."
  (let ((loop *uv-loop*))
    (unless (libuv-loop-escaped loop)
      (setf (libuv-loop-escaped loop) condition))
    (uv-stop (libuv-loop-ptr loop))))

(defmacro %keeping-escapes (&body body)
  "Run BODY, a callback's work inside uv_run. A SERIOUS-CONDITION it does not
handle goes to %KEEP-ESCAPE: nothing unwinds through libuv's C frames, which
leaves libuv mid-iteration and which Miser refuses (#52)."
  `(handler-case (progn ,@body)
     (serious-condition (c) (%keep-escape c))))

(defun %register (loop ptr kind data)
  (setf (gethash (%addr ptr) (libuv-loop-callbacks loop)) (cons kind data))
  ptr)

(defun %unregister (loop ptr)
  (remhash (%addr ptr) (libuv-loop-callbacks loop)))

(defun %lookup (loop ptr)
  (and loop (gethash (%addr ptr) (libuv-loop-callbacks loop))))

(defun %closing-p (loop ptr)
  (and loop (gethash (%addr ptr) (libuv-loop-closing-handles loop))))

(defun %loop-shut-p (loop)
  "True once CLOSE-LOOP has started on LOOP (closing) or finished (closed)."
  (or (libuv-loop-closing-p loop) (libuv-loop-closed-p loop)))

(defun %assert-loop-open (loop)
  (when (%loop-shut-p loop)
    (error 'event-loop-error :loop loop :message "libuv loop is closed"))
  loop)

(defun %free-ptr (ptr)
  (when (and (pointerp ptr) (not (null-pointer-p ptr)))
    (foreign-free ptr)))

;;; The wake queue: an atomic-protocol stack, pushed from any thread, emptied
;;; by the loop thread. Until 0.2.9 it was a plain PUSH / SHIFTF off SBCL: a
;;; push between the loop's read and clear was lost (python-backend-cffi#48).
(defun %steal-wake-queue (loop)
  "Atomically take and clear LOOP's wake-queue (newest-first)."
  (stack-atomic:atomic-pop-all (%wake-queue loop)))

(defun %push-wake-queue (loop function)
  "Atomically push FUNCTION onto LOOP's wake-queue."
  (stack-atomic:atomic-push function (%wake-queue loop))
  function)

(defun %wake-queue-pending-p (loop)
  "True while a WAKE-CALL callback is queued on LOOP."
  (not (null (stack-atomic:atomic-reference-value (%wake-queue loop)))))

(defun %work-pending-p (loop)
  "True while a SUBMIT task of LOOP is not finished or a WAKE-CALL callback is
queued. In this order: a task queues its callback, then stops counting."
  (or (submitted-work-p loop)
      (%wake-queue-pending-p loop)))

(defun %abort-handle (loop ptr)
  "Undo a half-made handle PTR of LOOP (its init or start failed)."
  (when (and (pointerp ptr) (not (null-pointer-p ptr)))
    (let ((entry (%lookup loop ptr)))
      (if entry
          (let ((eh (getf (cdr entry) :event-handle))
                (loop-ptr (libuv-loop-ptr loop)))
            (when eh
              (setf (slot-value eh 'ptr) (null-pointer)))
            (%close-handle loop ptr)
            (when (and (not (libuv-loop-closed-p loop))
                       loop-ptr (not (null-pointer-p loop-ptr)))
              (dotimes (i 64)
                (unless (%closing-p loop ptr)
                  (return))
                (%uv-run loop loop-ptr +uv-run-once+))))
          (%free-ptr ptr)))))

(defclass libuv-backend (event-backend)
  ()
  (:default-initargs :name "libuv"))

(defun make-libuv-backend ()
  (make-instance 'libuv-backend))

(register-event-backend-maker #'make-libuv-backend :preferred t)

(defclass libuv-loop (event-loop)
  ((ptr :initarg :ptr :reader libuv-loop-ptr)
   (async :initarg :async :reader libuv-loop-async)
   (wake-queue :initform (stack-atomic:make-atomic-reference :value '()) :reader %wake-queue)
   ;; #31: handle address -> (kind . plist), and handles in uv_close. Owned
   ;; by the thread driving the loop.
   (callbacks :initform (make-hash-table :test #'eql) :reader libuv-loop-callbacks)
   (closing-handles :initform (make-hash-table :test #'eql)
                    :reader libuv-loop-closing-handles)
   (closed :initform nil :accessor libuv-loop-closed-p)
   ;; #33: CLOSE-LOOP sets CLOSING under STATE-LOCK before it closes the
   ;; async handle; WAKE checks it and calls uv_async_send under the same
   ;; lock, so no thread touches the handle once closing has begun.
   (closing :initform nil :accessor libuv-loop-closing-p)
   (state-lock :initform (stack-concurrency:make-lock :name "libuv-loop state") :reader libuv-loop-state-lock)
   (submit-pool :initform nil :accessor libuv-loop-submit-pool)
   ;; #39: a default RUN refs the (normally unref'd) wake handle while
   ;; wake callbacks are queued or submitted work is unfinished; the async
   ;; callback drops the ref once neither is. Loop thread only.
   (wake-ref :initform nil :accessor libuv-loop-wake-ref-p)
   ;; #42: DEFER's FIFO, (handle . function) entries oldest first, drained by
   ;; one idle handle per loop (DEFER-IDLE, made on first use). Loop thread only.
   (defer-queue :initform nil :accessor libuv-loop-defer-queue)
   (defer-tail :initform nil :accessor libuv-loop-defer-tail)
   (defer-idle :initform nil :accessor libuv-loop-defer-idle)
   ;; Set by STOP, read and cleared when uv_run returns.
   (stop-requested :initform nil :accessor libuv-loop-stop-requested-p)
   (escaped :initform nil :accessor libuv-loop-escaped)))

(defclass libuv-handle (event-handle)
  ((ptr :initarg :ptr :reader libuv-handle-ptr)
   (kind :initarg :kind :reader libuv-handle-kind)))

(defun %ensure-submit-pool (loop)
  "LOOP's submit pool, made on first use. #40: under STATE-LOCK, so a pool is
never made once CLOSE-LOOP has begun (it sets CLOSING under the same lock)."
  (stack-concurrency:with-lock ((libuv-loop-state-lock loop))
    (%assert-loop-open loop)
    (or (libuv-loop-submit-pool loop)
        (setf (libuv-loop-submit-pool loop)
              (make-thread-pool
               :name (format nil "event-submit-~A"
                             (backend-name (event-loop-backend loop))))))))

(defun %shutdown-submit-pool (loop)
  "Stop LOOP's submit pool without joining it (0.2.4): idle workers exit, a
worker still running a thunk exits when it returns, and that thunk's result
is dropped (SUBMIT: the loop is closed). Queued thunks that did not start
never run."
  (let ((pool (libuv-loop-submit-pool loop)))
    (when pool
      (executor-shutdown pool :wait nil)
      (setf (libuv-loop-submit-pool loop) nil))))

(defcallback %uv-close-cb :void ((handle :pointer))
  (let* ((loop *uv-loop*)
         (entry (%lookup loop handle)))
    (when entry
      (let ((eh (getf (cdr entry) :event-handle)))
        (when eh
          (setf (slot-value eh 'ptr) (null-pointer)))))
    (when loop
      (remhash (%addr handle) (libuv-loop-closing-handles loop))
      (%unregister loop handle)))
  (foreign-free handle))

(defun %cb (name)
  "Resolve a defcallback at call time. SBCL can lift (callback X) to
   load-time-value, which blows up FASL load with Undefined callback."
  (cffi-sys:%callback name))

(defun %close-handle (loop ptr)
  (when (and (pointerp ptr) (not (null-pointer-p ptr)))
    (let ((addr (%addr ptr))
          (closing (libuv-loop-closing-handles loop)))
      (unless (gethash addr closing)
        (setf (gethash addr closing) t)
        (uv-close ptr (%cb '%uv-close-cb))))))

(defcallback %uv-timer-cb :void ((handle :pointer))
  (%keeping-escapes
   (let* ((loop *uv-loop*)
          (entry (%lookup loop handle)))
     (when entry
       (let* ((data (cdr entry))
              (fn (getf data :fn))
              (eh (getf data :event-handle)))
         (uv-timer-stop handle)
         (unwind-protect
              (when (and fn eh (not (event-handle-canceled-p eh)))
                (handler-case (funcall fn)
                  (error (e) (warn "timer callback error: ~A" e))))
           (%close-handle loop handle)))))))

(defun %defer-enqueue (loop entry)
  (let ((cell (list entry)))
    (if (libuv-loop-defer-tail loop)
        (setf (cdr (libuv-loop-defer-tail loop)) cell)
        (setf (libuv-loop-defer-queue loop) cell))
    (setf (libuv-loop-defer-tail loop) cell)))

(defun %defer-take-all (loop)
  "LOOP's deferred entries, oldest first; the queue is left empty."
  (prog1 (libuv-loop-defer-queue loop)
    (setf (libuv-loop-defer-queue loop) nil
          (libuv-loop-defer-tail loop) nil)))

(defcallback %uv-defer-cb :void ((handle :pointer))
  ;; #42: one idle handle per loop runs the entries queued when it fires, in
  ;; order; an entry deferred meanwhile waits for the next loop iteration
  ;; (asyncio call_soon). A non-local exit puts the entries not run back.
  (%keeping-escapes
   (let* ((loop *uv-loop*)
          (batch (and loop (%defer-take-all loop))))
     (unwind-protect
          (loop while batch
                do (destructuring-bind (eh . fn) (pop batch)
                     (unless (event-handle-canceled-p eh)
                       (handler-case (funcall fn)
                         (error (e) (warn "idle callback error: ~A" e))))))
       (when loop
         (when batch
           (setf (cdr (last batch)) (libuv-loop-defer-queue loop)
                 (libuv-loop-defer-queue loop) batch)
           (unless (libuv-loop-defer-tail loop)
             (setf (libuv-loop-defer-tail loop) (last batch))))
         (unless (or (libuv-loop-defer-queue loop) (%closing-p loop handle))
           (uv-idle-stop handle)))))))

(defcallback %uv-async-cb :void ((handle :pointer))
  (%keeping-escapes
   (let* ((loop *uv-loop*)
          (entry (%lookup loop handle)))
     (when entry
       (dolist (fn (nreverse (%steal-wake-queue loop)))
         (handler-case (funcall fn)
           (error (e)
             (warn "wake callback error: ~A" e))))
       ;; #39: queue drained; a default RUN may go idle again. A wake pushed
       ;; meanwhile is caught by RUN's check after uv_run returns.
       (when (and (libuv-loop-wake-ref-p loop)
                  (not (%work-pending-p loop)))
         (setf (libuv-loop-wake-ref-p loop) nil)
         (uv-unref handle))))))

(defcallback %uv-poll-cb :void ((handle :pointer) (status :int) (events :int))
  ;; event-protocol IO callback contract: (STATUS &optional CODE). Success is
  ;; (:OK); a failed poll (STATUS < 0, a UV_E* code; on Unix POLLERR arrives
  ;; as UV_EBADF and libuv has already stopped the poll) is (:ERROR STATUS).
  (declare (ignore events))
  (%keeping-escapes
   (let* ((loop *uv-loop*)
          (entry (%lookup loop handle)))
     (when entry
       (let* ((data (cdr entry))
              (fn (getf data :fn))
              (eh (getf data :event-handle)))
         (when (and fn eh (not (event-handle-canceled-p eh)))
           (handler-case
               (if (minusp status)
                   (funcall fn :error status)
                   (funcall fn :ok))
             (error (e)
               ;; The loop keeps running, so the callback's owner learns
               ;; nothing: name the status so a lost poll error is findable.
               (warn "poll callback error (uv status ~D): ~A" status e)))))))))

(defmethod make-event-loop ((backend libuv-backend) &key)
  (let* ((loop-ptr (foreign-alloc :uint8 :count (uv-loop-size)))
         (async-ptr (foreign-alloc :uint8 :count (uv-handle-size +uv-async+)))
         (loop-inited nil)
         (done nil))
    (unwind-protect
         (progn
           (%check (uv-loop-init loop-ptr) "uv_loop_init")
           (setf loop-inited t)
           (let ((loop (make-instance 'libuv-loop
                                      :backend backend
                                      :ptr loop-ptr
                                      :async async-ptr)))
             (%check (uv-async-init loop-ptr async-ptr (%cb '%uv-async-cb))
                     "uv_async_init")
             (uv-unref async-ptr)
             (%register loop async-ptr :async (list :loop loop))
             (setf done t)
             loop))
      (unless done
        (when loop-inited
          (ignore-errors (uv-loop-close loop-ptr)))
        (%free-ptr loop-ptr)
        (%free-ptr async-ptr)))))

(defun %uv-run-default (loop ptr)
  "uv_run LOOP in DEFAULT mode. True when it returned because of STOP."
  (let ((stopped nil))
    (unwind-protect (%uv-run loop ptr +uv-run-default+)
      (setf stopped (shiftf (libuv-loop-stop-requested-p loop) nil)))
    stopped))

(defmethod run ((backend libuv-backend) (loop libuv-loop) &key (stop-when-idle t))
  "STOP-WHEN-IDLE (default): return when no timer, idle or poll handle is
left, no WAKE-CALL callback is queued (#39) and every SUBMIT task has finished
(#55), or on STOP. NIL: run until STOP; the wake handle keeps the loop alive."
  (%assert-loop-open loop)
  (with-event-loop-var (loop)
    (let ((ptr (libuv-loop-ptr loop))
          (async (libuv-loop-async loop)))
      (if stop-when-idle
          ;; The wake handle is unref'd, so libuv alone would call a loop
          ;; with only queued wake callbacks or submitted work idle. Ref it
          ;; while there are any; re-check after uv_run for one that raced
          ;; its return.
          (unwind-protect
               (loop
                 (when (and (%work-pending-p loop)
                            (not (libuv-loop-wake-ref-p loop)))
                   (setf (libuv-loop-wake-ref-p loop) t)
                   (uv-ref async))
                 (when (or (%uv-run-default loop ptr)
                           (not (%work-pending-p loop)))
                   (return)))
            (when (libuv-loop-wake-ref-p loop)
              (setf (libuv-loop-wake-ref-p loop) nil)
              (uv-unref async)))
          (progn
            (uv-ref async)
            (unwind-protect (%uv-run-default loop ptr)
              (uv-unref async))))))
  loop)

(defmethod stop ((backend libuv-backend) (loop libuv-loop))
  (%assert-loop-open loop)
  (setf (libuv-loop-stop-requested-p loop) t)
  (uv-stop (libuv-loop-ptr loop))
  loop)

(defun %ensure-defer-idle (loop)
  "LOOP's one DEFER idle handle, made on first use."
  (or (libuv-loop-defer-idle loop)
      (let ((ptr (foreign-alloc :uint8 :count (uv-handle-size +uv-idle+)))
            (done nil))
        (unwind-protect
             (progn
               (%check (uv-idle-init (libuv-loop-ptr loop) ptr) "uv_idle_init")
               (%register loop ptr :defer (list :loop loop))
               (setf done t)
               (setf (libuv-loop-defer-idle loop) ptr))
          (unless done
            (%abort-handle loop ptr))))))

(defmethod defer ((backend libuv-backend) (loop libuv-loop) function &key)
  "#42: FUNCTION runs after the functions deferred before it (FIFO)."
  (%assert-loop-open loop)
  (let ((idle (%ensure-defer-idle loop))
        (eh (make-instance 'libuv-handle :loop loop :ptr (null-pointer) :kind :deferred)))
    (%check (uv-idle-start idle (%cb '%uv-defer-cb)) "uv_idle_start")
    (%defer-enqueue loop (cons eh function))
    eh))

(defmethod sleep* ((backend libuv-backend) (loop libuv-loop) seconds &key callback)
  (%assert-loop-open loop)
  (let* ((ptr (foreign-alloc :uint8 :count (uv-handle-size +uv-timer+)))
         (eh (make-instance 'libuv-handle :loop loop :ptr ptr :kind :timer))
         (ms (max 0 (round (* seconds 1000))))
         (fn (or callback (lambda ())))
         (done nil))
    (unwind-protect
         (progn
           (%check (uv-timer-init (libuv-loop-ptr loop) ptr) "uv_timer_init")
           (%register loop ptr :timer (list :fn fn :event-handle eh))
           ;; Start relative to registration, not the last loop iteration.
           (uv-update-time (libuv-loop-ptr loop))
           (%check (uv-timer-start ptr (%cb '%uv-timer-cb) ms 0) "uv_timer_start")
           (setf done t)
           eh)
      (unless done
        (%abort-handle loop ptr)))))

(defmethod cancel ((backend libuv-backend) (handle libuv-handle))
  (call-next-method)
  (let ((ptr (libuv-handle-ptr handle))
        (loop (event-handle-loop handle)))
    ;; Idempotent: timer/idle callbacks already uv_close + free the handle.
    ;; Never uv_*_stop a handle already in uv_close — libuv asserts
    ;; (uv_poll_stop: !uv__is_closing) which abort()s past ignore-errors.
    (let ((entry (%lookup loop ptr))
          (addr (and (pointerp ptr) (not (null-pointer-p ptr)) (%addr ptr))))
      (when (and addr entry (eq handle (getf (cdr entry) :event-handle))
                 (not (%closing-p loop ptr)))
        (case (libuv-handle-kind handle)
          (:timer (ignore-errors (uv-timer-stop ptr)))
          (:idle (ignore-errors (uv-idle-stop ptr)))
          (:poll (ignore-errors (uv-poll-stop ptr))))
        (%close-handle loop ptr))))
  handle)


(defun %uv-poll-events (direction)
  (ecase direction
    (:none 0)
    (:read +uv-readable+)
    (:write +uv-writable+)
    (:read-write (logior +uv-readable+ +uv-writable+))))

(defmethod register-io ((backend libuv-backend) (loop libuv-loop) fd direction callback &key)
  (%assert-loop-open loop)
  (when (eq direction :none)
    (error 'event-io-error
           :message "register-io DIRECTION cannot be :none (use update-io)"))
  (let* ((ptr (foreign-alloc :uint8 :count (uv-handle-size +uv-poll+)))
         (eh (make-instance 'libuv-handle :loop loop :ptr ptr :kind :poll))
         (events (%uv-poll-events direction))
         (done nil))
    (unwind-protect
         (progn
           (%check (uv-poll-init-fd (libuv-loop-ptr loop) ptr fd) "uv_poll_init")
           (%register loop ptr :poll (list :fn callback :event-handle eh))
           (%check (uv-poll-start ptr events (%cb '%uv-poll-cb)) "uv_poll_start")
           (setf done t)
           eh)
      (unless done
        (%abort-handle loop ptr)))))

(defmethod update-io ((backend libuv-backend) (handle libuv-handle) direction
                      &key (callback nil callbackp))
  "Change poll interest in place — never uv_close / re-init (avoids UV_EEXIST)."
  (unless (eq (libuv-handle-kind handle) :poll)
    (error 'event-io-error :message "update-io requires a poll handle"
           :handle handle))
  (when (event-handle-canceled-p handle)
    (error 'event-canceled :handle handle :message "update-io on canceled handle"))
  (let* ((ptr (libuv-handle-ptr handle))
         (loop (event-handle-loop handle))
         (entry (%lookup loop ptr))
         (events (%uv-poll-events direction)))
    (unless (and (pointerp ptr) (not (null-pointer-p ptr)) entry)
      (error 'event-io-error :message "update-io: poll handle not registered"
             :handle handle))
    (when (%closing-p loop ptr)
      (error 'event-io-error :message "update-io: poll handle is closing"
             :handle handle))
    (when callbackp
      (setf (getf (cdr entry) :fn) callback))
    (if (zerop events)
        (%check (uv-poll-stop ptr) "uv_poll_stop")
        (%check (uv-poll-start ptr events (%cb '%uv-poll-cb)) "uv_poll_start"))
    handle))

(defun %send-wake (loop)
  "uv_async_send to LOOP, which is open. Call with STATE-LOCK held."
  (%check (uv-async-send (libuv-loop-async loop)) "uv_async_send"))

(defmethod wake ((backend libuv-backend) (loop libuv-loop))
  "Thread-safe. Signals EVENT-LOOP-ERROR once LOOP is closing or closed."
  (stack-concurrency:with-lock ((libuv-loop-state-lock loop))
    (%assert-loop-open loop)
    (%send-wake loop))
  loop)

(defmethod wake-call ((backend libuv-backend) (loop libuv-loop) function)
  "Enqueue FUNCTION on LOOP and wake it (thread-safe). Signals EVENT-LOOP-ERROR
only when FUNCTION was not queued."
  ;; #59: queue and send under the lock CLOSE-LOOP takes first. An awake loop
  ;; can run FUNCTION before the send; its close then waits for the send.
  (stack-concurrency:with-lock ((libuv-loop-state-lock loop))
    (%assert-loop-open loop)
    (%push-wake-queue loop function)
    (%send-wake loop))
  loop)

(defun %loop-event-handles (loop)
  "EVENT-HANDLEs (timer / idle / poll) still registered on LOOP."
  (let ((handles (mapcar #'car (libuv-loop-defer-queue loop))))
    (maphash (lambda (addr entry)
               (declare (ignore addr))
               (let ((eh (getf (cdr entry) :event-handle)))
                 (when eh
                   (push eh handles))))
             (libuv-loop-callbacks loop))
    handles))

(defun close-loop (loop)
  "Release LOOP after RUN has returned: cancel its pending timer / idle / poll
   handles (their callbacks do not run), close the wake handle, drain the
   uv_close callbacks and uv_loop_close it, which frees the kqueue / epoll
   descriptor. Idempotent. From its start, WAKE and WAKE-CALL from any thread
   signal EVENT-LOOP-ERROR (#33)."
  (unless (libuv-loop-closed-p loop)
    ;; Taking the lock waits out a WAKE that is inside uv_async_send, and a
    ;; SUBMIT making the pool (#40): none is made after this.
    (stack-concurrency:with-lock ((libuv-loop-state-lock loop))
      (setf (libuv-loop-closing-p loop) t))
    (%shutdown-submit-pool loop)
    (let ((backend (event-loop-backend loop))
          (async (libuv-loop-async loop))
          (ptr (libuv-loop-ptr loop)))
      (dolist (eh (%loop-event-handles loop))
        (ignore-errors (cancel backend eh)))
      (let ((idle (libuv-loop-defer-idle loop)))
        (when idle
          (%defer-take-all loop)
          (ignore-errors (uv-idle-stop idle))
          (ignore-errors (%close-handle loop idle))))
      (ignore-errors (%close-handle loop async))
      ;; uv_close is async: NOWAIT runs the close callbacks without blocking
      ;; on a handle that is still active (ONCE would wait for it).
      (dotimes (i 64)
        (%uv-run loop ptr +uv-run-nowait+)
        (when (zerop (uv-loop-close ptr))
          (foreign-free ptr)
          (setf (libuv-loop-closed-p loop) t
                (slot-value loop 'ptr) (null-pointer)
                (slot-value loop 'async) (null-pointer))
          (return-from close-loop loop)))
      (%check (uv-loop-close ptr) "uv_loop_close")))
  loop)

(defmethod close-event-loop ((backend libuv-backend) (loop libuv-loop))
  (close-loop loop))


