;;; Stub for reading this .asd before cffi-grovel is installed (#. = read-time).
#.(progn
    (unless (find-package "CFFI-GROVEL")
      (make-package "CFFI-GROVEL" :use '())
      (export (intern "GROVEL-FILE" "CFFI-GROVEL") "CFFI-GROVEL"))
    nil)

(defsystem "event-backend-libuv"
  :version "0.2.16"
  :description "libuv backend for event-protocol (default; Windows/linux/darwin)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :defsystem-depends-on ("cffi-grovel" "asdf-native")
  :depends-on ("cffi" (:version "concurrency-protocol" "0.1.0") (:version "event-protocol" "0.9.0") "cl-stack-executors"
               (:version "atomic-protocol" "0.2.0"))
  :serial t
  :pathname "src"
  ;; Prefer overlay grovel-cache/ (no CC). Local-dev falls back to grovel-file.
  :components
  #.(let* ((asd (or *load-truename* *load-pathname*))
           (root (when asd (uiop:pathname-directory-pathname asd)))
           (cache (when root (probe-file (merge-pathnames "grovel-cache/grovel.cffi.lisp" root)))))
      (if cache
          '((:file "package")
            ;; $EVENT_PROTOCOL_NATIVE, native/ (overlay), lib/<os>-<arch>/
            ;; (checkout), then the system libuv (CFFI's search, incl. Homebrew).
            (:native-library "uv" :versions ("1") :env "EVENT_PROTOCOL_NATIVE" :system t)
            (:file "grovel-cached" :pathname "../grovel-cache/grovel.cffi")
            (:file "ffi")
            (:file "backend")
            (:file "submit"))
          '((:file "package")
            (:native-library "uv" :versions ("1") :env "EVENT_PROTOCOL_NATIVE" :system t)
            (cffi-grovel:grovel-file "grovel")
            (:file "ffi")
            (:file "backend")
            (:file "submit"))))
  :in-order-to ((test-op (test-op "event-backend-libuv/tests")))
  ;; Native-library overlays: lib/<os>-<arch>/ per platform, derived from the
  ;; :native-library components. The grovel output folds into the same platform.
  :properties
  (:cl-repo
   (:provides ("event-backend-libuv")
    :overlays
              ((:platform (:os "linux" :arch "amd64")
                :layers ((:role "cffi-grovel-output"
                          :files (("grovel/linux-amd64/grovel.cffi.lisp" . "grovel.cffi.lisp")))))
               (:platform (:os "linux" :arch "arm64")
                :layers ((:role "cffi-grovel-output"
                          :files (("grovel/linux-arm64/grovel.cffi.lisp" . "grovel.cffi.lisp")))))
               (:platform (:os "darwin" :arch "arm64")
                :layers ((:role "cffi-grovel-output"
                          :files (("grovel/darwin-arm64/grovel.cffi.lisp" . "grovel.cffi.lisp")))))
               (:platform (:os "darwin" :arch "amd64")
                :layers ((:role "cffi-grovel-output"
                          :files (("grovel/darwin-amd64/grovel.cffi.lisp" . "grovel.cffi.lisp")))))
               (:platform (:os "windows" :arch "amd64")
                :layers ((:role "cffi-grovel-output"
                          :files (("grovel/windows-amd64/grovel.cffi.lisp" . "grovel.cffi.lisp")))))))))

(defsystem "event-backend-libuv/tests"
  :depends-on ("event-backend-libuv" "event-protocol/conformance" "concurrency-protocol" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "conformance")
               ;; 0.2.4: closing with a busy SUBMIT; 0.2.5: wakes racing close (#33)
               (:file "close-test")
               ;; 0.2.6: loops on many threads at once (#31)
               (:file "threads-test")
               ;; 0.2.7: queued wakes keep a default run going (#39);
               ;; SUBMIT to a closed loop signals (#40)
               (:file "wake-test")
               ;; 0.2.8: DEFER runs in the order deferred (#42)
               (:file "defer-test")
               (:file "escape-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :event-backend-libuv/tests :run-conformance)
                      (error "event-protocol/conformance failed against libuv"))
                    (unless (symbol-call :event-backend-libuv/tests :run-local)
                      (error "event-backend-libuv/tests failed"))))
