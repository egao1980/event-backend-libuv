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
  "uv_run LOOP's PTR in MODE with *UV-LOOP* bound, for the callbacks."
  (let ((*uv-loop* loop))
    (uv-run ptr mode)))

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

;;; sb-ext:atomic-exchange is missing on some SBCL Windows builds (e.g. 2.4.11);
;;; compare-and-swap is the portable SBCL primitive for cons-cell places.
(defun %steal-wake-queue (loop)
  "Atomically take and clear LOOP's wake-queue (newest-first)."
  #+sbcl
  (return-from %steal-wake-queue
    (loop for old = (slot-value loop 'wake-queue)
          when (eq (sb-ext:compare-and-swap
                    (slot-value loop 'wake-queue) old nil)
                   old)
            return old))
  (shiftf (libuv-loop-wake-queue loop) nil))

(defun %push-wake-queue (loop function)
  "Atomically push FUNCTION onto LOOP's wake-queue."
  #+sbcl
  (return-from %push-wake-queue
    (loop for old = (slot-value loop 'wake-queue)
          when (eq (sb-ext:compare-and-swap
                    (slot-value loop 'wake-queue)
                    old (cons function old))
                   old)
            return function))
  (push function (libuv-loop-wake-queue loop)))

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

(defclass libuv-loop (event-loop)
  ((ptr :initarg :ptr :reader libuv-loop-ptr)
   (async :initarg :async :reader libuv-loop-async)
   (wake-queue :initform nil :accessor libuv-loop-wake-queue)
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
   (state-lock :initform (bt:make-lock "libuv-loop state") :reader libuv-loop-state-lock)
   (submit-pool :initform nil :accessor libuv-loop-submit-pool)))

(defclass libuv-handle (event-handle)
  ((ptr :initarg :ptr :reader libuv-handle-ptr)
   (kind :initarg :kind :reader libuv-handle-kind)))

(defun %ensure-submit-pool (loop)
  (or (libuv-loop-submit-pool loop)
      (setf (libuv-loop-submit-pool loop)
            (make-thread-pool
             :name (format nil "event-submit-~A"
                           (backend-name (event-loop-backend loop)))))))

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
      (let* ((data (cdr entry))
             (fn (getf data :fn))
             (eh (getf data :event-handle)))
        (uv-timer-stop handle)
        (unwind-protect
             (when (and fn eh (not (event-handle-canceled-p eh)))
               (handler-case (funcall fn)
                 (error (e) (warn "timer callback error: ~A" e))))
          (%close-handle loop handle))))))

(defcallback %uv-idle-cb :void ((handle :pointer))
  (let* ((loop *uv-loop*)
         (entry (%lookup loop handle)))
    (when entry
      (let* ((data (cdr entry))
             (fn (getf data :fn))
             (eh (getf data :event-handle)))
        (uv-idle-stop handle)
        (unwind-protect
             (when (and fn eh (not (event-handle-canceled-p eh)))
               (handler-case (funcall fn)
                 (error (e) (warn "idle callback error: ~A" e))))
          (%close-handle loop handle))))))

(defcallback %uv-async-cb :void ((handle :pointer))
  (let* ((loop *uv-loop*)
         (entry (%lookup loop handle)))
    (when entry
      (dolist (fn (nreverse (%steal-wake-queue loop)))
        (handler-case (funcall fn)
          (error (e)
            (warn "wake callback error: ~A" e)))))))

(defcallback %uv-poll-cb :void ((handle :pointer) (status :int) (events :int))
  ;; event-protocol IO callback contract: (STATUS &optional CODE). Success is
  ;; (:OK); a failed poll (STATUS < 0, a UV_E* code; on Unix POLLERR arrives
  ;; as UV_EBADF and libuv has already stopped the poll) is (:ERROR STATUS).
  (declare (ignore events))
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
              (warn "poll callback error (uv status ~D): ~A" status e))))))))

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

(defmethod run ((backend libuv-backend) (loop libuv-loop) &key (stop-when-idle t))
  (%assert-loop-open loop)
  (with-event-loop-var (loop)
    (let ((ptr (libuv-loop-ptr loop))
          (async (libuv-loop-async loop)))
      (unless stop-when-idle
        (uv-ref async))
      (unwind-protect
           (%uv-run loop ptr +uv-run-default+)
        (unless stop-when-idle
          (uv-unref async)))))
  loop)

(defmethod stop ((backend libuv-backend) (loop libuv-loop))
  (%assert-loop-open loop)
  (uv-stop (libuv-loop-ptr loop))
  loop)

(defmethod defer ((backend libuv-backend) (loop libuv-loop) function &key)
  (%assert-loop-open loop)
  (let* ((ptr (foreign-alloc :uint8 :count (uv-handle-size +uv-idle+)))
         (eh (make-instance 'libuv-handle :loop loop :ptr ptr :kind :idle))
         (done nil))
    (unwind-protect
         (progn
           (%check (uv-idle-init (libuv-loop-ptr loop) ptr) "uv_idle_init")
           (%register loop ptr :idle (list :fn function :event-handle eh))
           (%check (uv-idle-start ptr (%cb '%uv-idle-cb)) "uv_idle_start")
           (setf done t)
           eh)
      (unless done
        (%abort-handle loop ptr)))))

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

(defmethod wake ((backend libuv-backend) (loop libuv-loop))
  "Thread-safe. Signals EVENT-LOOP-ERROR once LOOP is closing or closed."
  (bt:with-lock-held ((libuv-loop-state-lock loop))
    (%assert-loop-open loop)
    (%check (uv-async-send (libuv-loop-async loop)) "uv_async_send"))
  loop)

(defmethod wake-call ((backend libuv-backend) (loop libuv-loop) function)
  "Enqueue FUNCTION on LOOP and wake it (thread-safe)."
  (%assert-loop-open loop)
  (%push-wake-queue loop function)
  (wake backend loop)
  loop)

(defun %loop-event-handles (loop)
  "EVENT-HANDLEs (timer / idle / poll) still registered on LOOP."
  (let ((handles '()))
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
  (%shutdown-submit-pool loop)
  (unless (libuv-loop-closed-p loop)
    ;; Taking the lock waits out a WAKE that is inside uv_async_send.
    (bt:with-lock-held ((libuv-loop-state-lock loop))
      (setf (libuv-loop-closing-p loop) t))
    (let ((backend (event-loop-backend loop))
          (async (libuv-loop-async loop))
          (ptr (libuv-loop-ptr loop)))
      (dolist (eh (%loop-event-handles loop))
        (ignore-errors (cancel backend eh)))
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


