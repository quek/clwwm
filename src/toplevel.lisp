;;;; 実行ファイル (save-lisp-and-die) のエントリポイントと CLI
(in-package #:clwwm)

(defparameter *usage* "clwwm - Common Lisp 製 Wayland コンポジタ / ウィンドウマネージャ

使い方: clwwm [オプション]
  -c, --config FILE     設定ファイル (既定: ~/.config/clwwm/init.lisp)
      --swank-port N    Swank (REPL) のポート (既定: 4005)
      --no-swank        Swank を起動しない
  -h, --help            このヘルプ

環境変数:
  CLWWM_MOD=alt|logo    Mod キー (既定: ネスト実行なら Alt、実機なら Logo)
  XKB_DEFAULT_LAYOUT 等  キーボード配列 (設定ファイルの *xkb-layout* でも指定可)
")

(defun parse-args (args)
  (loop while args
        do (let ((a (pop args)))
             (cond ((member a '("-h" "--help") :test #'string=)
                    (write-string *usage*) (finish-output) (sb-ext:exit :code 0 :abort t))
                   ((member a '("-c" "--config") :test #'string=) (setf *config-file* (pop args)))
                   ((string= a "--swank-port") (setf *swank-port* (parse-integer (pop args))))
                   ((string= a "--no-swank") (setf *swank-port* nil))
                   (t (format *error-output* "clwwm: unknown option ~a~%~a" a *usage*)
                      (sb-ext:exit :code 2 :abort t))))))

(defun toplevel ()
  (parse-args (rest sb-ext:*posix-argv*))
  (handler-case (main)
    (sb-sys:interactive-interrupt () (sb-ext:exit :code 130 :abort t))
    (error (e)
      (format *error-output* "clwwm: fatal: ~a~%" e)
      (finish-output *error-output*)
      (sb-ext:exit :code 1 :abort t)))
  (finish-output)
  (sb-ext:exit :code 0 :abort t))
