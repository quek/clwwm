(eval-when (:compile-toplevel :load-toplevel :execute)
  (defparameter *clwwm-root*
    (make-pathname :name nil :type nil :version nil
                   :defaults (or *load-truename* *default-pathname-defaults*)))
  (defparameter *protocol-dir*
    (namestring (merge-pathnames "build/protocols/" *clwwm-root*)))
  ;; wlroots のヘッダが要求するプロトコルヘッダを生成する
  (uiop:run-program (list "bash"
                          (namestring (merge-pathnames "scripts/gen-protocols.sh" *clwwm-root*))
                          *protocol-dir*)
                    :output *error-output* :error-output *error-output*))

(defsystem "clwwm"
  :description "A Wayland compositor / window manager in Common Lisp (wlroots via CFFI)"
  :depends-on ("cffi" "cffi-grovel" "alexandria" "swank")
  :defsystem-depends-on ("cffi-grovel")
  :serial t
  :components
  ((:module "src"
    :serial t
    :components
    ((:file "package")
     (:cffi-grovel-file
      "grovel"
      :cc-flags #.(append (list "-DWLR_USE_UNSTABLE" (format nil "-I~a" *protocol-dir*))
                          (uiop:split-string
                           (string-trim '(#\Newline #\Space)
                                        (uiop:run-program
                                         '("pkg-config" "--cflags" "wlroots-0.19" "wayland-server")
                                         :output :string))
                           :separator " ")))
     (:file "ffi")
     (:file "listener")
     (:file "wm")
     (:file "ime")
     (:file "ui")
     (:file "quit")
     (:file "picker")
     (:file "launcher")
     (:file "help")
     (:file "prompt")
     (:file "screenshot")
     (:file "neko-sprites")
     (:file "neko")
     (:file "input")
     (:file "layer")
     (:file "lock")
     (:file "server")
     (:file "repl")
     (:file "toplevel")))))
