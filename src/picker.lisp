;;;; Mod+l でウィンドウの一覧を出して、フォーカスするものを選ぶ
;;;;
;;;; eval.lisp と同じ仕組み: 小さな浮動ターミナルに一覧を出し、入力した番号か文字を
;;;; (pick-window "...") という式として評価ファイル (req) に書く。コンポジタがそれを評価する。
(in-package #:clwwm)

(defvar *picker-app-id* "clwwm.pick")
(defvar *picker-command*
  "ghostty --gtk-single-instance=false --class=clwwm.pick --title=windows --window-width=90 --window-height=20 -e sh ~a"
  "ウィンドウ選択用ターミナルを開くコマンド。~a がスクリプトのファイル名になる。")

(defvar *picker-windows* '() "いま一覧に出しているウィンドウ (番号 = 位置 + 1)")

(defparameter *picker-script* "D=~a
cat \"$D/windows\"
printf '番号か文字 (空のまま Enter でやめる): '
IFS= read -r line || exit 0
[ -n \"$line\" ] || exit 0
esc=$(printf '%s' \"$line\" | sed 's/\\\\/\\\\\\\\/g; s/\"/\\\\\"/g')
rm -f \"$D/res\"
printf '(pick-window \"%s\")' \"$esc\" > \"$D/req.tmp\" && mv \"$D/req.tmp\" \"$D/req\"
i=0
while [ ! -e \"$D/res\" ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i+1)); done
rm -f \"$D/res\"
")

(defun picker-candidates ()
  "一覧に出すウィンドウ: 直近に使った順。全モニター。"
  (append (remove-if-not (lambda (w) (member w *windows*)) *mru*)
          (remove-if (lambda (w) (member w *mru*)) *windows*)))

(defun picker-line (i w)
  (format nil "~2d  ~a  ~a  [~a~:[~; 浮動~]]"
          (1+ i) (or (win-app-id w) "?") (or (win-title w) "")
          (or (win-mon w) "?") (win-floating w)))

(defvar *picker-pull* nil "T なら、選んだウィンドウをフォーカス中のフレームへ持ってくる")

(defun pick-window (query)
  "QUERY が番号ならその番号の、文字なら app-id かタイトルに含む最初のウィンドウへフォーカスする。"
  (let* ((n (ignore-errors (parse-integer query)))
         (w (if n
                (nth (1- n) *picker-windows*)
                (find-if (lambda (w)
                           (and (member w *windows*)
                                (or (search query (or (win-app-id w) "") :test #'char-equal)
                                    (search query (or (win-title w) "") :test #'char-equal))))
                         *picker-windows*))))
    (cond ((and w (member w *windows*))
           (if *picker-pull* (pull-window w) (focus-and-show w))
           (format nil "~a" (win-app-id w)))
          (t "見つかりません"))))

(defun show-window-picker (&key pull)
  "ウィンドウの一覧 (浮動ターミナル) を開く。すでに開いていれば閉じる。"
  (unless (find-window-by-app-id *picker-app-id*)
    (setf *picker-windows* (picker-candidates)
          *picker-pull* pull)
    (ensure-directories-exist (eval-dir))
    (with-open-file (out (concatenate 'string (eval-dir) "windows")
                         :direction :output :if-exists :supersede :external-format :utf-8)
      (loop for w in *picker-windows* for i from 0 do (write-line (picker-line i w) out)))
    (start-eval-polling))
  (toggle-popup-terminal *picker-app-id* *picker-command* "clwwm-eval/pick.sh"
                         (lambda (out) (format out *picker-script* (eval-dir)))))
