(in-package #:event-backend-libuv)

;;; #31: handle entries live on their LIBUV-LOOP (CALLBACKS / CLOSING
;;; tables), never in process-global tables. A loop is driven by one thread
;;; at a time; every uv_run goes through %UV-RUN, which binds *UV-LOOP*, so a
;;; libuv callback finds its loop's tables in its own thread's binding. No
;;; lock, nothing shared between loops on different threads.

(defvar *uv-loop* nil
  "The LIBUV-LOOP whose uv_run is on this thread's stack (bound by %UV-RUN).")

(defun %addr (ptr) (pointer-address ptr))

(defun %uv-run (loop mode)
  "uv_run LOOP in MODE with *UV-LOOP* bound, for the callbacks."
  (let ((*uv-loop* loop))
    (uv-run (libuv-loop-ptr loop) mode)))

(defun %register (loop ptr kind data)
  (setf (gethash (%addr ptr) (libuv-loop-callbacks loop)) (cons kind data))
  ptr)

(defun %unregister (loop ptr)
  (remhash (%addr ptr) (libuv-loop-callbacks loop)))

(defun %lookup (loop ptr)
  (and loop (gethash (%addr ptr) (libuv-loop-callbacks loop))))

(defun %closing-p (loop ptr)
  (and loop (gethash (%addr ptr) (libuv-loop-closing-handles loop))))

(defun %free-ptr (ptr)
  (when (and (pointerp ptr) (not (null-pointer-p ptr)))
    (foreign-free ptr)))

(defun %abort-handle (loop ptr)
  "Undo a half-made handle PTR of LOOP: its init failed, or its start did and
libuv knows it. Then the close callback frees it."
  (let ((entry (%lookup loop ptr)))
    (cond (entry
           (setf (slot-value (getf (cdr entry) :event-handle) 'ptr) (null-pointer))
           (%close-handle loop ptr))
          (t (%free-ptr ptr)))))

(defclass libuv-backend (event-backend)
  ()
  (:default-initargs :name "libuv"))

(defun make-libuv-backend ()
  (make-instance 'libuv-backend))

(register-event-backend-maker #'make-libuv-backend :preferred t)

(defclass libuv-loop (event-loop)
  ((ptr :initarg :ptr :reader libuv-loop-ptr)
   (async :initarg :async :reader libuv-loop-async)
   ;; #31: handle address -> (kind . plist), and handles in uv_close. Owned
   ;; by the thread driving the loop.
   (callbacks :initform (make-hash-table :test #'eql) :reader libuv-loop-callbacks)
   (closing-handles :initform (make-hash-table :test #'eql)
                    :reader libuv-loop-closing-handles)
   (submit-pool :initform nil :accessor libuv-loop-submit-pool)
   (wake-hold :initform nil :accessor libuv-loop-wake-hold
              :documentation "See %HOLD-WAKE. Loop thread only.")
   ;; #42: DEFER's FIFO, (handle . function) entries oldest first, drained by
   ;; one idle handle per loop (DEFER-IDLE, made on first use). Loop thread only.
   (defer-queue :initform nil :accessor libuv-loop-defer-queue)
   (defer-tail :initform nil :accessor libuv-loop-defer-tail)
   (defer-idle :initform nil :accessor libuv-loop-defer-idle)
   (stopped :initform nil :accessor libuv-loop-stopped-p
            :documentation "True once the RUN in progress was told to return.")))

(defclass libuv-handle (event-handle)
  ((ptr :initarg :ptr :reader libuv-handle-ptr)
   (kind :initarg :kind :reader libuv-handle-kind)))

(defun %ensure-submit-pool (loop)
  "LOOP's submit pool, made on first use. #40: never once a close has begun."
  (with-open-event-loop (loop)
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
  (let* ((loop *uv-loop*)
         (entry (%lookup loop handle)))
    (when entry
      (destructuring-bind (&key fn event-handle) (cdr entry)
        (unless (event-handle-canceled-p event-handle)
          (call-event-callback loop "timer" fn)))
      ;; A RUN inside FN may have closed and freed it already.
      (when (eq entry (%lookup loop handle))
        (%close-handle loop handle)))))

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
  ;; (asyncio call_soon).
  (let ((loop *uv-loop*))
    (loop for (eh . fn) in (%defer-take-all loop)
          until (event-loop-closed-p loop)
          unless (event-handle-canceled-p eh)
            do (call-event-callback loop "defer" fn))
    ;; A close has stopped it, and a RUN inside a callback may have freed it.
    (unless (or (event-loop-closed-p loop) (libuv-loop-defer-queue loop))
      (uv-idle-stop handle))))

(defun %hold-wake (loop why)
  "Whether LOOP's wake handle keeps uv_run going: WHY is :RUN (a RUN until STOP),
:WORK (a default RUN with work libuv does not know: #39, #55) or NIL."
  (if why
      (uv-ref (libuv-loop-async loop))
      (uv-unref (libuv-loop-async loop)))
  (setf (libuv-loop-wake-hold loop) why))

(defcallback %uv-async-cb :void ((handle :pointer))
  (declare (ignore handle))
  (let ((loop *uv-loop*))
    (run-wake-calls loop)
    ;; A default RUN may go idle again. A wake pushed meanwhile is caught by its
    ;; check after uv_run returns.
    (when (and (eq :work (libuv-loop-wake-hold loop))
               (not (event-loop-work-pending-p loop)))
      (%hold-wake loop nil))))

(defcallback %uv-poll-cb :void ((handle :pointer) (status :int) (events :int))
  ;; event-protocol IO callback contract: (STATUS &optional CODE). Success is
  ;; (:OK); a failed poll (STATUS < 0, a UV_E* code; on Unix POLLERR arrives
  ;; as UV_EBADF and libuv has already stopped the poll) is (:ERROR STATUS).
  (declare (ignore events))
  (let* ((loop *uv-loop*)
         (entry (%lookup loop handle)))
    (when entry
      (destructuring-bind (&key fn event-handle) (cdr entry)
        (cond ((event-handle-canceled-p event-handle))
              ;; The status is in the warning: when FN fails, its owner learns
              ;; nothing of the lost poll error.
              ((minusp status)
               (call-event-callback loop (format nil "poll (uv status ~D)" status)
                                    fn :error status))
              (t (call-event-callback loop "poll" fn :ok)))))))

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

(defun %run-until-idle (loop)
  "The wake handle is unref'd, so libuv alone would call a loop with only queued
wake calls or submitted work idle. Hold it while there are any; look again after
uv_run for one that raced its return."
  (loop
    (when (and (event-loop-work-pending-p loop)
               (null (libuv-loop-wake-hold loop)))
      (%hold-wake loop :work))
    (%uv-run loop +uv-run-default+)
    (when (or (libuv-loop-stopped-p loop)
              (not (event-loop-work-pending-p loop)))
      (return))))

(defmethod run ((backend libuv-backend) (loop libuv-loop) &key (stop-when-idle t))
  (with-event-loop-run (backend loop)
    (let ((outer-hold (libuv-loop-wake-hold loop))) ; of a RUN this one is inside of
      (%hold-wake loop (if stop-when-idle nil :run))
      (unwind-protect
           (if stop-when-idle
               (%run-until-idle loop)
               (%uv-run loop +uv-run-default+))
        (%hold-wake loop outer-hold)
        (setf (libuv-loop-stopped-p loop) nil)))))

(defmethod break-event-loop ((backend libuv-backend) (loop libuv-loop))
  (setf (libuv-loop-stopped-p loop) t)
  (uv-stop (libuv-loop-ptr loop)))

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
  (check-event-loop-open loop)
  (let ((idle (%ensure-defer-idle loop))
        (eh (make-instance 'libuv-handle :loop loop :ptr (null-pointer) :kind :deferred)))
    (%check (uv-idle-start idle (%cb '%uv-defer-cb)) "uv_idle_start")
    (%defer-enqueue loop (cons eh function))
    eh))

(defmethod sleep* ((backend libuv-backend) (loop libuv-loop) seconds &key callback)
  (check-event-loop-open loop)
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
  ;; Idempotent: a fired timer is closed already. uv_close stops the handle.
  (let* ((ptr (libuv-handle-ptr handle))
         (loop (event-handle-loop handle))
         (entry (%lookup loop ptr)))
    (when (and entry (eq handle (getf (cdr entry) :event-handle)))
      (%close-handle loop ptr)))
  handle)


(defun %uv-poll-events (direction)
  (ecase direction
    (:none 0)
    (:read +uv-readable+)
    (:write +uv-writable+)
    (:read-write (logior +uv-readable+ +uv-writable+))))

(defmethod register-io ((backend libuv-backend) (loop libuv-loop) fd direction callback &key)
  (check-event-loop-open loop)
  (when (eq direction :none)
    (error 'event-io-error
           :message "register-io DIRECTION cannot be :none (use update-io)"))
  (unless (typep fd '(unsigned-byte 31)) ; a C int
    (error 'event-io-error
           :message (format nil "register-io: ~S is not a file descriptor" fd)))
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

(defmethod signal-event-loop ((backend libuv-backend) (loop libuv-loop))
  (%check (uv-async-send (libuv-loop-async loop)) "uv_async_send"))

(defmethod cancel-event-handles ((backend libuv-backend) (loop libuv-loop))
  (%shutdown-submit-pool loop)
  (dolist (eh (loop for (nil . data) being the hash-values of (libuv-loop-callbacks loop)
                    when (getf data :event-handle) collect it))
    (cancel backend eh))
  (dolist (entry (%defer-take-all loop))
    (cancel backend (car entry)))
  (let ((idle (shiftf (libuv-loop-defer-idle loop) nil)))
    (when idle
      (%close-handle loop idle))))

(defun %drain-and-close (loop &optional (seconds 5))
  "Run LOOP's uv_close callbacks until uv_loop_close takes it, for SECONDS at most.
#61: on Windows one round can be too early. A completion port hands packets to one
running thread at a time, and the thread that was in RUN counts while it is still
busy, so NOWAIT finds nothing yet."
  (loop with deadline = (+ (get-internal-real-time) (* seconds internal-time-units-per-second))
        do (%uv-run loop +uv-run-nowait+)
           (let ((status (uv-loop-close (libuv-loop-ptr loop))))
             (when (zerop status)
               (return))
             (when (> (get-internal-real-time) deadline)
               (%check status "uv_loop_close")))
           (sleep 0.001)))

(defmethod release-event-loop ((backend libuv-backend) (loop libuv-loop))
  "uv_loop_close frees the kqueue / epoll descriptor."
  (%close-handle loop (libuv-loop-async loop))
  (%drain-and-close loop)
  (foreign-free (libuv-loop-ptr loop))
  (setf (slot-value loop 'ptr) (null-pointer)
        (slot-value loop 'async) (null-pointer)))


