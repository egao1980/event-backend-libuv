(in-package #:event-backend-libuv)

;;; Default hop-off runner: per-loop cl-stack-executors thread pool.
;;; Do not specialize onto uv_queue_work (ForkJoinPool.commonPool footgun).

(defun %unless-loop-closed (loop task)
  "Run TASK (a thunk plus its hop back to LOOP). 0.2.4: CLOSE-EVENT-LOOP no
longer waits for running thunks, so one may finish after LOOP closed. Its
hop back then fails; that failure, and the unhandled-error warning that
follows it, are dropped: nobody is left to deliver to."
  (handler-bind ((warning (lambda (w)
                            (when (%loop-shut-p loop)
                              (muffle-warning w)))))
    (handler-case (funcall task)
      (error (e)
        (unless (%loop-shut-p loop)
          (error e))))))

(defun %finish-submitted (loop)
  "A task of LOOP is done. The last one wakes a default RUN, which may be idle now."
  (when (zerop (stack-atomic:atomic-integer-decf (%submitted loop)))
    (handler-case (wake (event-loop-backend loop) loop)
      (event-loop-error () nil))))        ; closed meanwhile

(defmethod submit ((backend libuv-backend) (loop libuv-loop) thunk
                   &key callback error-callback executor)
  "#40: signals EVENT-LOOP-ERROR once LOOP is closing or closed, before any
pool is made or EXECUTOR is called. #55: a default RUN waits until the task has
finished, so an EXECUTOR must run every task it takes."
  (%assert-loop-open loop)
  (let ((run (or executor (executor-runner (%ensure-submit-pool loop)))))
    (call-next-method backend loop thunk
                      :callback callback
                      :error-callback error-callback
                      :executor
                      (lambda (task)
                        (let ((taken nil))
                          (stack-atomic:atomic-integer-incf (%submitted loop))
                          (unwind-protect
                               (progn
                                 (funcall run
                                          (lambda ()
                                            (unwind-protect (%unless-loop-closed loop task)
                                              (%finish-submitted loop))))
                                 (setf taken t))
                            (unless taken ; EXECUTOR refused it
                              (%finish-submitted loop))))))))
