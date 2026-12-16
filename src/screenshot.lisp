;;;; スクリーンショット (niri 風): Print = 範囲を選ぶ、Ctrl+Print = 画面、Alt+Print = ウィンドウ
;;;;
;;;; 撮影は grim (wlr-screencopy)、範囲選択は slurp、クリップボードは wl-copy に任せる。
;;;; Nix のパッケージはこれらを PATH に足す。撮った画像はファイルに保存し、クリップボードにも入る。
(in-package #:clwwm)

(defvar *screenshot-path* "~/Pictures/Screenshots/Screenshot from %Y-%m-%d %H-%M-%S.png"
  "保存先。strftime の書式が使え、先頭の ~ は HOME になる。NIL ならファイルには保存せずクリップボードだけ。")

(defparameter *screenshot-script*
  "pattern=$1; shift
if [ -n \"$pattern\" ]; then
  case $pattern in '~/'*) pattern=$HOME/${pattern#'~/'};; esac
  out=$(date \"+$pattern\")
  mkdir -p \"$(dirname \"$out\")\"
else
  out=$(mktemp --suffix=.png)
fi
\"$@\" \"$out\" || exit 1
wl-copy --type image/png < \"$out\"
command -v notify-send >/dev/null && notify-send -i \"$out\" 'スクリーンショット' \"$out\"
[ -n \"$pattern\" ] || rm -f \"$out\"
"
  "$1 = 保存先の書式、残りは「出力ファイル名を最後に付けて grim を呼ぶ」コマンド。")

(defun screenshot (&rest grim-args)
  (spawn (list* "sh" "-c" *screenshot-script* "sh" (or *screenshot-path* "") "grim" grim-args)))

(defun screenshot-region ()
  "範囲を選んで撮る (Esc で取りやめ)。"
  (spawn (list "sh" "-c"
               (concatenate 'string "g=$(slurp) || exit 0; "
                            "exec sh -c \"$0\" sh \"$1\" grim -g \"$g\"")
               *screenshot-script* (or *screenshot-path* ""))))

(defun screenshot-screen ()
  "選択中のモニター全体を撮る。"
  (if *selmon*
      (screenshot "-o" (mon-name *selmon*))
      (screenshot)))

(defun screenshot-window (&optional (w (focused-or-nil)))
  "フォーカス中のウィンドウの範囲を撮る (他のウィンドウが重なっていれば、それも写る)。"
  (when w
    (screenshot "-g" (format nil "~d,~d ~dx~d" (win-x w) (win-y w) (win-w w) (win-h w)))))
