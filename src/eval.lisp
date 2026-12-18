;;;; Lisp の式の評価 (evaluate-string) と、Mod+: の以前の版 (*popup-style* :terminal)
;;;;
;;;; 既定の版 (clwwm 自身が入力欄を描く) は prompt.lisp。
;;;; 以前の版では、入力欄と結果表示を小さな浮動ターミナルに任せる。
;;;; ターミナル内のシェルスクリプトが、入力した 1 行をファイル (req) に書き、
;;;; コンポジタがそれを評価して結果をファイル (res) に書き戻し、スクリプトが表示する。
;;;; 評価はコンポジタ本体のスレッドで行うので、REPL (Swank) と同じように状態を直接触れる。
(in-package #:clwwm)

(defvar *eval-app-id* "clwwm.eval")
(defvar *eval-command*
  "ghostty --gtk-single-instance=false --class=clwwm.eval --title=eval --window-width=100 --window-height=12 -e sh ~a"
  "評価用ターミナルを開くコマンド。~a がスクリプトのファイル名になる。
浮動ウィンドウで開く (app-id が clwwm.eval のもの)。")

(defvar *eval-timer* nil)
(defvar *eval-waiting* nil "T の間、入力ファイルをタイマーで見に行く")
(defvar *eval-seen* nil "評価用ウィンドウが 1 度でも現れたか (閉じられたら監視をやめる)")

(defun eval-dir ()
  (format nil "~a/clwwm-eval/" (runtime-dir)))

(defparameter *eval-script* "D=~a
rm -f \"$D/req\" \"$D/res\"
printf 'clwwm: Lisp の式を評価する (空のまま Enter でやめる)\\n: '
IFS= read -r line || exit 0
[ -n \"$line\" ] || exit 0
printf '%s' \"$line\" > \"$D/req.tmp\" && mv \"$D/req.tmp\" \"$D/req\"
i=0
while [ ! -e \"$D/res\" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done
cat \"$D/res\" 2>/dev/null || echo '(応答がありません)'
rm -f \"$D/res\"
printf '\\n[Enter] で閉じる'
read -r _
")

(defun evaluate-string (text)
  "TEXT の式を clwwm パッケージで順に評価して、標準出力と最後の値を文字列にする。
エラーはコンポジタを止めずに、メッセージとして返す。2 つ目の値は、エラーになったら T。"
  (let ((out (make-string-output-stream)) (error-p nil))
    (let ((*standard-output* out) (*error-output* out)
          (*package* (find-package :clwwm))
          (*print-pretty* nil) (*print-length* 50) (*print-level* 5))
      (handler-case
          (with-input-from-string (in text)
            (let ((values '()))
              (loop for form = (read in nil in)
                    until (eq form in)
                    do (setf values (multiple-value-list (eval form))))
              (format out "~&~:[=> ~{~s~^, ~}~;=> (値なし)~]" (null values) values)))
        (serious-condition (e)
          (setf error-p t)
          (format out "~&エラー: ~a" e))))
    (let ((s (get-output-stream-string out)))
      (values (if (> (length s) 3000) (concatenate 'string (subseq s 0 3000) "…") s)
              error-p))))

(defun poll-eval-request ()
  "入力ファイルが来ていれば評価して、結果ファイルを書く。"
  (let* ((dir (eval-dir))
         (req (concatenate 'string dir "req")))
    (if (find-window-by-app-id *eval-app-id*)
        (setf *eval-seen* t)
        (when *eval-seen* (setf *eval-waiting* nil)))
    (when (probe-file req)
      (let ((text (uiop:read-file-string req :external-format :utf-8)))
        (delete-file req)
        (let ((result (evaluate-string text))
              (tmp (concatenate 'string dir "res.tmp")))
          (with-open-file (o tmp :direction :output :if-exists :supersede :external-format :utf-8)
            (write-string result o))
          (sb-unix:unix-rename tmp (concatenate 'string dir "res")))
        (setf *eval-waiting* nil)))))

(cffi:defcallback eval-poll :int ((data :pointer))
  (declare (ignore data))
  (unwind-protect
       (handler-case (poll-eval-request)
         (serious-condition (e)
           (format *error-output* "~&clwwm: eval error: ~a~%" e)
           (setf *eval-waiting* nil)))
    (when *eval-waiting* (wl-event-source-timer-update *eval-timer* 50)))
  0)

(defun start-eval-polling ()
  (unless *eval-timer*
    (setf *eval-timer* (wl-event-loop-add-timer (wl-display-get-event-loop *display*)
                                                (cffi:callback eval-poll) (cffi:null-pointer))))
  (setf *eval-waiting* t *eval-seen* nil)
  (wl-event-source-timer-update *eval-timer* 50))

(defun show-eval-prompt-terminal ()
  "式の入力欄 (浮動ターミナル) を開く。すでに開いていれば閉じる。
*popup-style* が :terminal のときに使う、ghostty による以前の版。"
  (unless (find-window-by-app-id *eval-app-id*)
    (ensure-directories-exist (eval-dir))
    (start-eval-polling))
  (toggle-popup-terminal *eval-app-id* *eval-command* "clwwm-eval/prompt.sh"
                         (lambda (out) (format out *eval-script* (eval-dir)))))
