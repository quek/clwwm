;;;; REPL (Swank) と設定ファイル
;;;;
;;;; Swank は :fd-handler 方式で動かし、wl のイベントループ上のタイマから
;;;; serve-event を回す。これで REPL からの評価が Wayland のメインスレッド上で
;;;; 行われ、wlroots の関数を安全に呼べる。
(in-package #:clwwm)

(defvar *swank-port* 4005 "NIL なら Swank を起動しない")
(defvar *startup-hooks* '() "コンポジタ起動後に 1 回呼ばれる関数 (関数を push する)")
(defvar *config-file* nil)
(defvar *tick-source* nil)

(cffi:defcallback repl-tick :int ((data :pointer))
  (declare (ignore data))
  ;; C のフレームを抜けて例外が伝播しないよう serious-condition まで捕まえ、必ずタイマーを再設定する
  (unwind-protect
       (handler-case (sb-sys:serve-event 0)
         (serious-condition (e) (format *error-output* "~&clwwm: repl error: ~a~%" e)))
    (wl-event-source-timer-update *tick-source* 10))
  0)

(defun start-repl-server (event-loop)
  (when *swank-port*
    (setf swank:*communication-style* :fd-handler)
    (handler-case
        (progn
          (swank:create-server :port *swank-port* :dont-close t)
          (setf *tick-source* (wl-event-loop-add-timer event-loop (cffi:callback repl-tick)
                                                       (cffi:null-pointer)))
          (wl-event-source-timer-update *tick-source* 10)
          (format t "clwwm: swank listening on 127.0.0.1:~a~%" *swank-port*))
      (error (e)
        (format t "clwwm: swank not started: ~a~%" e)))))

(defun stop-repl-server ()
  (when *tick-source*
    (wl-event-source-remove *tick-source*)
    (setf *tick-source* nil))
  (when *swank-port*
    (ignore-errors (swank:stop-server *swank-port*))))

(defun config-path ()
  (or *config-file*
      (sb-ext:posix-getenv "CLWWM_CONFIG")
      (let ((xdg (or (sb-ext:posix-getenv "XDG_CONFIG_HOME")
                     (format nil "~a/.config" (sb-ext:posix-getenv "HOME")))))
        (format nil "~a/clwwm/init.lisp" xdg))))

(defun load-user-config ()
  (let ((path (config-path)))
    (when (probe-file path)
      (handler-case
          (let ((*package* (find-package '#:clwwm)))
            (load path)
            (format t "clwwm: loaded ~a~%" path))
        (error (e) (format t "clwwm: error in ~a: ~a~%" path e))))))

(defun run-startup-hooks ()
  (dolist (f (reverse *startup-hooks*))
    (handler-case (funcall f)
      (error (e) (format t "clwwm: startup hook error: ~a~%" e)))))

(defun reload ()
  "ソースを再コンパイルして、稼働中のコンポジタに反映する (状態は保たれる)。
開発シェルの Swank から呼ぶ。"
  (asdf:load-system :clwwm)
  (arrange-layers)
  :reloaded)
