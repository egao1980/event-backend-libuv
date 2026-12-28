(in-package #:event-backend-libuv/tests)

(defun %elapsed-since (start)
  (/ (- (get-internal-real-time) start) internal-time-units-per-second))

(defun %wait-for (box seconds)
  (loop with start = (get-internal-real-time)
        until (or (car box) (> (%elapsed-since start) seconds))
        do (sleep 0.01))
  (car box))

;; #61: uv_loop_close was busy on Windows now and then. The thread that was in RUN
;; still counted as the completion port's one running thread.
(deftest close-while-the-thread-of-run-is-busy
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (returned (list nil))
         (release (list nil))
         (runner (stack-concurrency:make-thread
                  (lambda ()
                    (run eb el :stop-when-idle nil)
                    (setf (car returned) t)
                    (loop with start = (get-internal-real-time)
                          until (or (car release) (> (%elapsed-since start) 1))))
                  :name "busy runner")))
    (stop eb el)
    (ok (%wait-for returned 5) "RUN returned")
    (wake eb el)
    (ok (eq el (handler-case (close-event-loop eb el)
                 (error (e) e))))
    (setf (car release) t)
    (stack-concurrency:join-thread runner)))

;;; #33: WAKE-CALL from other threads while CLOSE-EVENT-LOOP runs. Before
;;; 0.2.5 a thread could pass the closed check and then uv_async_send on the
;;; async handle that close had already freed. Now every late wake signals
;;; EVENT-LOOP-ERROR, and nothing else.

(deftest wake-call-racing-close-signals-event-loop-error
  (let ((unexpected '())
        (lock (stack-concurrency:make-lock :name "race results")))
    (dotimes (round 20)
      (let* ((eb (make-libuv-backend))
             (el (make-event-loop eb))
             (go (list nil))
             (threads
               (loop for i below 4
                     collect (stack-concurrency:make-thread
                              (lambda ()
                                (%wait-for go 5)
                                (loop repeat 2000
                                      do (handler-case (wake-call eb el (lambda () nil))
                                           (event-loop-error () (return))
                                           (error (e)
                                             (stack-concurrency:with-lock (lock)
                                               (push e unexpected))
                                             (return)))))
                              :name "wake-call racer"))))
        (setf (car go) t)
        (sleep 0.001)
        (close-event-loop eb el)
        (mapc #'stack-concurrency:join-thread threads)))
    (ok (null unexpected)
        (format nil "only EVENT-LOOP-ERROR after close; ~D others, first: ~A"
                (length unexpected) (first unexpected)))))

(defun run-local ()
  "This repo's own tests (beside the shared conformance suite)."
  (rove:run-suite :event-backend-libuv/tests))
