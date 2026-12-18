(in-package #:event-backend-libuv/tests)

(defun run-conformance ()
  "Set backend maker and run shared event-protocol/conformance suite."
  (assert (typep (funcall event-protocol:*default-event-backend-maker*)
                 'libuv-backend))
  (setf event-protocol/conformance:*test-backend-maker*
        #'make-libuv-backend)
  (rove:run (asdf:find-system "event-protocol/conformance")))
