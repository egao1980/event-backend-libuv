(in-package #:event-backend-libuv/tests)

;;; #42: DEFER runs callbacks in the order they were deferred (asyncio
;;; call_soon order), a callback deferred from a callback runs after the
;;; ones already queued, and a cancelled one is skipped.

(deftest defer-runs-in-order
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (seen '()))
    (unwind-protect
         (progn
           (dolist (tag '(:a :b :c :d))
             (let ((tag tag))
               (defer eb el (lambda () (push tag seen)))))
           (run eb el)
           (ok (equal '(:a :b :c :d) (reverse seen)) (format nil "FIFO: ~S" (reverse seen)))
           (setf seen '())
           (defer eb el (lambda ()
                          (push :a seen)
                          (defer eb el (lambda () (push :c seen)))))
           (defer eb el (lambda () (push :b seen)))
           (run eb el)
           (ok (equal '(:a :b :c) (reverse seen))
               (format nil "deferred from a callback: after the queued ones: ~S" (reverse seen)))
           (setf seen '())
           (defer eb el (lambda () (push :a seen)))
           (let ((h (defer eb el (lambda () (push :b seen)))))
             (defer eb el (lambda () (push :c seen)))
             (cancel eb h))
           (run eb el)
           (ok (equal '(:a :c) (reverse seen)) (format nil "cancelled one skipped: ~S" (reverse seen))))
      (close-event-loop eb el))))

(deftest defer-pending-at-close
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (ran nil))
    (defer eb el (lambda () (setf ran t)))
    (close-event-loop eb el)
    (ok (not ran) "a pending defer does not run once the loop is closed")))

(deftest timer-delay-starts-at-registration
  (dolist (in-callback '(nil t))
    (let* ((eb (make-libuv-backend))
           (el (make-event-loop eb))
           (elapsed nil))
      (unwind-protect
           (flet ((arm ()
                    ;; Leave the loop clock idle longer than the timer.
                    (sleep 0.2)
                    (let ((start (get-internal-real-time)))
                      (event-protocol:sleep*
                       eb el 0.1
                       :callback (lambda ()
                                   (setf elapsed
                                         (/ (- (get-internal-real-time) start)
                                            internal-time-units-per-second)))))))
             (if in-callback (defer eb el #'arm) (arm))
             (run eb el)
             (ok (and elapsed (>= elapsed 0.07))
                 (format nil "timer elapsed ~A seconds, in callback: ~S"
                         elapsed in-callback)))
        (close-event-loop eb el)))))
