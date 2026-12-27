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

(defvar *source-dir* nil
  "reload が読むソースのディレクトリ。NIL なら環境変数 CLWWM_SRC、それも無ければ ASDF のソース位置。")

(defparameter *reload-files* '("wm" "ui" "picker" "launcher" "help" "prompt" "screenshot" "neko-sprites" "neko" "ime" "input" "layer" "lock" "server") ; clwwm.asd と同じ順
  "reload で読み直すファイル (読み込み順)。コールバックを持つ listener / repl と、
C から得る定数の grovel と ffi は対象外 (変えたときは再起動が要る)。")

(defun source-dir ()
  (let ((dir (or *source-dir*
                 (sb-ext:posix-getenv "CLWWM_SRC")
                 (merge-pathnames "src/" (asdf:system-source-directory :clwwm)))))
    (let ((dir (uiop:ensure-directory-pathname dir)))
      (unless (probe-file (merge-pathnames "wm.lisp" dir))
        (error "clwwm: ソースが見つからない: ~a (*source-dir* か CLWWM_SRC を設定する)" dir))
      dir)))

(defun reload ()
  "作業ツリーのソースと設定ファイルを読み直して、稼働中のコンポジタに反映する (ウィンドウなどの状態は保たれる)。
Nix でビルドした実行ファイルは、ビルド時のソースを抱えているので ASDF では更新できない。
そのため、ソースを 1 ファイルずつ load する。"
  (let ((dir (source-dir)))
    (dolist (f *reload-files*)
      (load (merge-pathnames (format nil "~a.lisp" f) dir)))
    ;; キーバインドは状態なので、既定 → 設定ファイルの順に作り直す。defcmd のコマンドも、消したものが残らないように空にする。
    ;; 起動フックは再登録しても走らない (起動時だけ) ので捨てる。表示モードは今のまま保つ。
    (let ((*startup-hooks* *startup-hooks*)
          (mode *output-mode*))
      (install-default-bindings)
      (setf *commands* '())
      (load-user-config)
      (setf *output-mode* mode))
    (arrange-layers)
    (format t "clwwm: reloaded from ~a~%" dir)
    :reloaded))
