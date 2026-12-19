(in-package #:event-backend-libuv/tests)

;;; #52: a serious condition a callback does not handle leaves RUN, as it
;;; did, but only after uv_run has returned: before 0.2.14 it unwound through
;;; libuv's C frames, which Miser refuses.

(define-condition escape-test-fatal (serious-condition) ())

(defun %escape-through (schedule)
  "SCHEDULE a callback that signals ESCAPE-TEST-FATAL on a fresh loop and RUN
it. Then check the condition left RUN and the loop still runs callbacks."
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb)))
    (unwind-protect
         (progn
           (funcall schedule eb el (lambda () (error 'escape-test-fatal)))
           (ok (typep (handler-case (progn (run eb el) :returned)
                        (serious-condition (c) c))
                      'escape-test-fatal)
               "the condition leaves RUN")
           (let ((ran nil))
             (wake-call eb el (lambda () (setf ran t)))
             (run eb el)
             (ok ran "the loop runs callbacks afterwards")))
      (close-event-loop eb el))))

(deftest serious-condition-from-wake-call-leaves-run
  (%escape-through (lambda (eb el fn) (wake-call eb el fn))))

(deftest serious-condition-from-defer-leaves-run
  (%escape-through (lambda (eb el fn) (defer eb el fn))))

(deftest serious-condition-from-sleep-leaves-run
  (%escape-through (lambda (eb el fn) (sleep* eb el 0 :callback fn))))

(deftest errors-from-callbacks-still-warn-and-continue
  (let* ((eb (make-libuv-backend))
         (el (make-event-loop eb))
         (after nil))
    (unwind-protect
         (progn
           (handler-bind ((warning #'muffle-warning))
             (wake-call eb el (lambda () (error "plain")))
             (wake-call eb el (lambda () (setf after t)))
             (run eb el))
           (ok after "the next callback ran"))
      (close-event-loop eb el))))
