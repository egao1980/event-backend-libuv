(in-package #:event-backend-libuv/tests)

;;; #31: one loop per thread, many threads at once. Before 0.2.6 every
;;; handle's entry lived in two process-global hash tables; loops on
;;; several threads corrupted them ("Corrupt NEXT-chain",
;;; "uv_loop_close failed: resource busy or locked (-16)").

(defparameter *thread-count* 8)
(defparameter *rounds* 40)

#+(and sbcl (not windows))
(defun %tcp-pair ()
  "Connected loopback TCP sockets (server-side . client-side) and the listener."
  (let ((listener (make-instance 'sb-bsd-sockets:inet-socket
                                 :type :stream :protocol :tcp))
        (client (make-instance 'sb-bsd-sockets:inet-socket
                               :type :stream :protocol :tcp)))
    (setf (sb-bsd-sockets:sockopt-reuse-address listener) t)
    (sb-bsd-sockets:socket-bind listener #(127 0 0 1) 0)
    (sb-bsd-sockets:socket-listen listener 4)
    (multiple-value-bind (addr port) (sb-bsd-sockets:socket-name listener)
      (sb-bsd-sockets:socket-connect client addr port))
    (let ((server (sb-bsd-sockets:socket-accept listener)))
      (values server client listener))))

(defun %one-round (eb)
  "Make a loop, run timers, an idle, a canceled timer, a timer left pending
for CLOSE-EVENT-LOOP and (SBCL, not Windows) a poll on a loopback TCP
socket; close the loop. Return how many callbacks ran and how many were due."
  (let* ((el (make-event-loop eb))
         (fired 0)
         (due 6)
         (sockets '()))
    (unwind-protect
         (flet ((fire ()
                  (when (= (incf fired) due)
                    (stop eb el))))
           (dotimes (i 4)
             (sleep* eb el (* 0.001 i) :callback #'fire))
           (defer eb el #'fire)
           (cancel eb (sleep* eb el 0.001 :callback (lambda () (incf fired 100))))
           (sleep* eb el 30 :callback (lambda () (incf fired 100)))
           (sleep* eb el 5 :callback (lambda () (stop eb el)))
           #+(and sbcl (not windows))
           (multiple-value-bind (server client listener) (%tcp-pair)
             (setf sockets (list server client listener))
             (let (h)
               (setf h (register-io eb el (sb-bsd-sockets:socket-file-descriptor server)
                                    :read
                                    (lambda (status &optional code)
                                      (declare (ignore code))
                                      (cancel eb h)
                                      (when (eq status :ok) (fire)))))
               (sb-bsd-sockets:socket-send client "x" 1)))
           #-(and sbcl (not windows))
           (fire)
           (run eb el :stop-when-idle nil)
           (values fired due))
      (close-event-loop eb el)
      #+(and sbcl (not windows))
      (mapc #'sb-bsd-sockets:socket-close sockets))))

(deftest loops-on-many-threads-at-once
  (let* ((eb (make-libuv-backend))
         (lock (stack-concurrency:make-lock :name "thread results"))
         (problems '())
         (rounds-ok 0)
         (go (list nil))
         (threads
           (loop for i below *thread-count*
                 collect (stack-concurrency:make-thread
                          (lambda ()
                            (%wait-for go 5)
                            (handler-bind ((warning
                                             (lambda (w)
                                               (stack-concurrency:with-lock (lock)
                                                 (push w problems))
                                               (muffle-warning w))))
                              (dotimes (r *rounds*)
                                (handler-case
                                    (multiple-value-bind (fired due) (%one-round eb)
                                      (stack-concurrency:with-lock (lock)
                                        (if (eql fired due)
                                            (incf rounds-ok)
                                            (push (format nil "~D of ~D callbacks" fired due)
                                                  problems))))
                                  (error (e)
                                    (stack-concurrency:with-lock (lock)
                                      (push e problems)))))))
                          :name (format nil "loop thread ~D" i)))))
    (setf (car go) t)
    ;; Before the fix a corrupted table could leave a loop running forever:
    ;; fail after a deadline instead of hanging the suite.
    (let ((start (get-internal-real-time)))
      (loop while (and (some #'stack-concurrency:thread-alive-p threads)
                       (< (%elapsed-since start) 120))
            do (sleep 0.1)))
    (ok (notany #'stack-concurrency:thread-alive-p threads)
        (format nil "~D of ~D threads still running after 120 s"
                (count-if #'stack-concurrency:thread-alive-p threads) (length threads)))
    (ok (= rounds-ok (* *thread-count* *rounds*))
        (format nil "~D of ~D rounds ok; ~D problems, first: ~A"
                rounds-ok (* *thread-count* *rounds*)
                (length problems) (car (last problems))))))
