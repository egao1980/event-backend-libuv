;; Loopback TCP sockets for the poll handles in threads-test (#31).
#+sbcl
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-bsd-sockets))

(defpackage #:event-backend-libuv/tests
  (:use #:cl #:rove #:event-protocol #:event-backend-libuv)
  (:shadowing-import-from #:event-protocol #:run))
(in-package #:event-backend-libuv/tests)
