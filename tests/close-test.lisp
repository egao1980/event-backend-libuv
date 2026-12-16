(in-package #:event-backend-libuv/tests)

;;; 0.2.4 (cl-stack-code#59): CLOSE-EVENT-LOOP does not wait for a SUBMIT
;;; thunk that is still running (a blocked HTTP request kept a CLI turn alive
;;; after its timeout). The thunk's late result is dropped: the loop is closed.

(defun %elapsed-since (start)
  (/ (- (get-internal-real-time) start) internal-time-units-per-second))

(defun %wait-for (box seconds)
  (loop with start = (get-internal-real-time)
        until (or (car box) (> (%elapsed-since start) seconds))
        do (sleep 0.01))
  (car box))

(deftest close-does-not-wait-for-a-running-submit
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (release (list nil))
         (started (list nil))
         (finished (list nil))
         (delivered (list nil)))
    (unwind-protect
         (progn
           (submit eb el
                   (lambda ()
                     (setf (car started) t)
                     (%wait-for release 5)
                     (setf (car finished) t)
                     :late)
                   :callback (lambda (value) (setf (car delivered) (list :value value)))
                   :error-callback (lambda (e) (setf (car delivered) (list :error e))))
           (ok (%wait-for started 5) "the thunk runs")
           (sleep* eb el 0.05 :callback (lambda () (stop eb el)))
           (run eb el :stop-when-idle nil)
           (let ((start (get-internal-real-time)))
             (close-event-loop eb el)
             (ok (< (%elapsed-since start) 1)
                 (format nil "close returned after ~,2f s" (%elapsed-since start))))
           (setf (car release) t)
           (ok (%wait-for finished 5) "the thunk still finishes")
           (sleep 0.2)
           (ok (null (car delivered)) "its result is dropped"))
      (setf (car release) t))))

(deftest close-then-close-is-idempotent-with-a-busy-submit
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (release (list nil))
         (started (list nil)))
    (unwind-protect
         (progn
           (submit eb el (lambda () (setf (car started) t) (%wait-for release 5)))
           (%wait-for started 5)
           (close-event-loop eb el)
           (ok (progn (close-event-loop eb el) t) "a second close is a no-op"))
      (setf (car release) t))))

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

(deftest wake-after-close-signals-event-loop-error
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb)))
    (close-event-loop eb el)
    (ok (signals (wake eb el) 'event-loop-error))
    (ok (signals (wake-call eb el (lambda () nil)) 'event-loop-error))))

(defun run-local ()
  "This repo's own tests (beside the shared conformance suite)."
  (rove:run-suite :event-backend-libuv/tests))
