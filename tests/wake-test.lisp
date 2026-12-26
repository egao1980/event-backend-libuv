(in-package #:event-backend-libuv/tests)

;;; #39: the wake handle is unref'd, so before 0.2.7 a default RUN on a loop
;;; with nothing but a queued WAKE-CALL returned without running it.

(deftest wake-queued-before-run-is-delivered
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (ran 0))
    (unwind-protect
         (progn
           (wake-call eb el (lambda () (incf ran)))
           (run eb el)
           (ok (= ran 1) (format nil "a default run delivers it (ran ~D)" ran)))
      (close-event-loop eb el))))

(deftest submit-callback-queued-before-run-is-delivered
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (got nil))
    (unwind-protect
         (progn
           ;; Synchronous executor: the hop back is queued before RUN.
           (submit eb el (lambda () :done)
                   :callback (lambda (v) (setf got v))
                   :executor (lambda (task) (funcall task)))
           (run eb el)
           (ok (eq got :done) "the completion callback runs"))
      (close-event-loop eb el))))

;;; #55: a default RUN returned while a worker still ran the thunk, so the
;;; callback never ran.

(defun %run-seconds (eb el)
  "RUN with its defaults. → the seconds it took."
  (let ((start (get-internal-real-time)))
    (run eb el)
    (/ (- (get-internal-real-time) start) internal-time-units-per-second)))

(deftest a-default-run-waits-for-submitted-work
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (got '()))
    (flet ((note (v) (push v got)))
      (unwind-protect
           (progn
             (submit eb el (lambda () (sleep 0.2) :value) :callback #'note)
             (run eb el)
             (ok (equal '(:value) got) "the callback ran")
             (submit eb el (lambda () (sleep 0.1) (error "no"))
                     :error-callback (lambda (e) (note (princ-to-string e))))
             (run eb el)
             (ok (equal "no" (first got)) "the error callback ran")
             (submit eb el (lambda () (sleep 0.1) 1)
                     :callback (lambda (v)
                                 (note v)
                                 (submit eb el (lambda () (sleep 0.1) 2) :callback #'note)))
             (run eb el)
             (ok (equal '(2 1) (subseq got 0 (min 2 (length got))))
                 "work submitted from a callback counts too")
             (dotimes (i 20)
               (submit eb el (lambda () (sleep 0.01) :many) :callback #'note))
             (run eb el)
             (ok (= 20 (count :many got)) "every one of 20")
             (ok (< (%run-seconds eb el) 0.1) "with nothing left, RUN returns at once"))
        (close-event-loop eb el)))))

(deftest submitted-work-without-a-callback-ends-the-run
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (ran nil))
    (unwind-protect
         (progn
           (submit eb el (lambda () (sleep 0.1) (setf ran t)))
           (ok (< (%run-seconds eb el) 5) "RUN returns")
           (ok ran "after the thunk")
           (ok (signals (submit eb el (lambda ()) :executor (lambda (task)
                                                              (declare (ignore task))
                                                              (error "full")))))
           (ok (< (%run-seconds eb el) 0.1) "a task the executor refused is not waited for"))
      (close-event-loop eb el))))

(deftest stop-does-not-wait-for-submitted-work
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (got nil))
    (unwind-protect
         (progn
           (submit eb el (lambda () (sleep 0.5) :late) :callback (lambda (v) (setf got v)))
           (sleep* eb el 0.05 :callback (lambda () (stop eb el)))
           (ok (< (%run-seconds eb el) 0.4) "STOP ends the run")
           (ok (null got))
           (run eb el)
           (ok (eq :late got) "the next run delivers it"))
      (close-event-loop eb el))))

(deftest wake-from-another-thread-while-run-is-active
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (order '()))
    (unwind-protect
         (progn
           ;; A wake made (and finished) by another thread from inside a
           ;; callback, with nothing else left on the loop.
           (defer eb el
             (lambda ()
               (push :defer order)
               (stack-concurrency:join-thread
                (stack-concurrency:make-thread
                 (lambda ()
                   (wake-call eb el (lambda () (push :wake order))))
                 :name "waker"))))
           (run eb el)
           (ok (equal (reverse order) '(:defer :wake))
               (format nil "the late wake runs in the same run: ~S" (reverse order)))
           ;; A wake from another thread while a timer keeps the loop busy.
           (setf order '())
           (sleep* eb el 0.3 :callback (lambda () (push :timer order)))
           (let ((waker (stack-concurrency:make-thread
                         (lambda ()
                           (sleep 0.05)
                           (wake-call eb el (lambda () (push :wake order))))
                         :name "waker")))
             (run eb el)
             (stack-concurrency:join-thread waker))
           (ok (equal (reverse order) '(:wake :timer))
               (format nil "wake runs before the timer: ~S" (reverse order))))
      (close-event-loop eb el))))

(deftest stop-still-ends-a-default-run-with-wakes-queued
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (ran '()))
    (unwind-protect
         (progn
           (wake-call eb el (lambda ()
                              (push 1 ran)
                              (stop eb el)
                              (wake-call eb el (lambda () (push 2 ran)))))
           (run eb el)
           (ok (equal ran '(1)) (format nil "stop wins: ~S" ran))
           (run eb el)
           (ok (equal ran '(2 1)) (format nil "the next run delivers the rest: ~S" ran)))
      (close-event-loop eb el))))

;;; http-backend-async#105: one long-lived loop (RUN :STOP-WHEN-IDLE NIL on
;;; a pump thread) takes work from many threads through WAKE-CALL. Every
;;; callback runs exactly once.

(defparameter *wakers* 8)
(defparameter *wakes-per-thread* 500)

(defun %shared-loop-round (eb &key (stop-when-idle nil))
  (let* ((el (make-event-loop eb))
         (n (* *wakers* *wakes-per-thread*))
         (counts (make-array n :initial-element 0))
         (go (list nil))
         (done-lock (stack-concurrency:make-lock :name "done"))
         (done 0)
         pump)
    (unwind-protect
         (progn
           ;; Prime it the way the shared I/O group does.
           (wake-call eb el (lambda ()))
           (setf pump (stack-concurrency:make-thread
                       (lambda ()
                         (if stop-when-idle
                             ;; Busy loop: a long timer keeps a default run alive.
                             (let ((h (sleep* eb el 60 :callback (lambda ()))))
                               (wake-call eb el (lambda () nil))
                               (run eb el)
                               (cancel eb h))
                             (run eb el :stop-when-idle nil)))
                       :name "pump"))
           (let ((wakers
                   (loop for w below *wakers*
                         collect (let ((w w))
                                   (stack-concurrency:make-thread
                                    (lambda ()
                                      (%wait-for go 5)
                                      (dotimes (i *wakes-per-thread*)
                                        (let ((id (+ (* w *wakes-per-thread*) i)))
                                          (wake-call eb el
                                                     (lambda ()
                                                       (incf (aref counts id))
                                                       (when (= (stack-concurrency:with-lock (done-lock)
                                                                  (incf done))
                                                                n)
                                                         (stop eb el)))))))
                                    :name "waker")))))
             (setf (car go) t)
             (mapc #'stack-concurrency:join-thread wakers))
           (stack-concurrency:join-thread pump)
           counts)
      (when (and pump (stack-concurrency:thread-alive-p pump))
        (ignore-errors (wake-call eb el (lambda () (stop eb el))))
        (stack-concurrency:join-thread pump))
      (close-event-loop eb el))))

(deftest many-threads-wake-call-one-running-loop
  (let ((eb (make-libuv-backend)))
    (dolist (stop-when-idle '(nil t))
      (let ((counts (%shared-loop-round eb :stop-when-idle stop-when-idle)))
        (ok (every (lambda (c) (= c 1)) counts)
            (format nil "stop-when-idle ~A: every callback once (~D missing, ~D repeated)"
                    stop-when-idle
                    (count 0 counts)
                    (count-if (lambda (c) (> c 1)) counts)))))))

;;; #40: SUBMIT to a closed loop ran the thunk (or made a new worker pool)
;;; and dropped its callback. Now it signals EVENT-LOOP-ERROR first.

(deftest submit-to-closed-loop-signals
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (ran 0)
         (executed 0))
    (close-event-loop eb el)
    (ok (signals (submit eb el (lambda () (incf ran))) 'event-loop-error)
        "default executor")
    (ok (null (event-backend-libuv::libuv-loop-submit-pool el))
        "no worker pool is made")
    (ok (signals (submit eb el (lambda () (incf ran))
                         :executor (lambda (task) (incf executed) (funcall task)))
                 'event-loop-error)
        "caller's executor")
    (ok (and (zerop ran) (zerop executed)) "neither the thunk nor the executor ran")))

(deftest submit-to-closing-loop-signals
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (ran 0))
    (unwind-protect
         (progn
           ;; CLOSE-EVENT-LOOP sets CLOSING first.
           (setf (event-backend-libuv::libuv-loop-closing-p el) t)
           (ok (signals (submit eb el (lambda () (incf ran))) 'event-loop-error))
           (ok (signals (submit eb el (lambda () (incf ran))
                                :executor (lambda (task) (funcall task)))
                        'event-loop-error))
           (ok (null (event-backend-libuv::libuv-loop-submit-pool el)))
           (ok (zerop ran)))
      (setf (event-backend-libuv::libuv-loop-closing-p el) nil)
      (close-event-loop eb el))))

;;; 0.2.9: the wake queue was a plain PUSH / SHIFTF off SBCL. A push between
;;; the loop thread's read and clear was lost (python-backend-cffi#48: a
;;; promise never settled on CCL and ECL).

(deftest wake-calls-from-many-threads-all-run
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (threads 4)
         (per 5000)
         (ran 0))                       ; loop thread only
    (unwind-protect
         (let ((wakers nil))
           (defer eb el
             (lambda ()
               (setf wakers
                     (loop for i below threads
                           collect (stack-concurrency:make-thread
                                    (lambda ()
                                      (dotimes (k per)
                                        (wake-call eb el (lambda () (incf ran)))))
                                    :name "waker")))
               ;; STOP queued after every waker is done: whatever was queued
               ;; before it runs first, in its batch or an earlier one
               (stack-concurrency:make-thread
                (lambda ()
                  (mapc #'stack-concurrency:join-thread wakers)
                  (wake-call eb el (lambda () (stop eb el))))
                :name "stopper")))
           (run eb el :stop-when-idle nil)
           (ok (= ran (* threads per))
               (format nil "~D of ~D wake callbacks ran" ran (* threads per))))
      (close-event-loop eb el))))
