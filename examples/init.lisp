;;;; ~/.config/clwwm/init.lisp の例 (パッケージは clwwm。コンポジタ起動時に読まれる)
;;;;
;;;; 実行中でも REPL (M-x slime-connect localhost 4005) から同じ式を評価すれば反映される。

;;; --- 基本設定
(setf *terminal* "ghostty --gtk-single-instance=false"
      *launcher* "noctalia msg panel-toggle launcher" ; fuzzel なら "fuzzel"
      *gap* 10
      *border* 3
      *mfact* 0.55
      *focus-follows-mouse* t)

;;; --- 色 (RGBA, 0.0-1.0)
(setf *background-color* '(0.10 0.12 0.18 1.0)
      *border-color-focused* '(0.55 0.75 1.0 1.0)
      *border-color-unfocused* '(0.22 0.24 0.30 1.0))

;;; --- キーボード (起動時に有効。未指定なら XKB_DEFAULT_* / us)
;; (setf *xkb-layout* "jp")
;; (setf *xkb-options* "ctrl:nocaps")
;; (setf *repeat-rate* 30 *repeat-delay* 400)

;;; --- 日本語入力 (fcitx5)。アプリの text-input と IME はコンポジタが中継する
;; (push (lambda () (spawn "fcitx5 -d -r")) *startup-hooks*)

;;; --- キーバインド ("Mod" は Alt (ネスト時) か Super (実機))
(bind "Mod+b" (lambda () (spawn "firefox")))
(bind "Mod+Shift+r" #'reload)                       ; ソース再読み込み (開発時)
(bind "Mod+m" (lambda () (setf *layout* :monocle) (arrange)))
(bind "Mod+t" (lambda () (setf *layout* :tile) (arrange)))
;; 音量キーなど (XF86 系はそのまま bind できる)
(bind "XF86AudioRaiseVolume" (lambda () (spawn "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%+")))
(bind "XF86AudioLowerVolume" (lambda () (spawn "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-")))
;; 不要な既定バインドを外す
;; (unbind "Mod+d")

;;; --- ウィンドウルール (app-id / タイトルの部分一致)
(add-rule :app-id "pavucontrol" :floating t)
(add-rule :app-id "firefox" :workspace 2)
(add-rule :title "Picture-in-Picture" :floating t)
;; 任意の処理: (add-rule :app-id "foo" :fn (lambda (w) ...))

;;; --- 起動時に走らせるもの (バー、壁紙など)
(push (lambda ()
        (spawn "swaybg -c '#1a1e2e'")
        (spawn "waybar"))
      *startup-hooks*)

;; ;; Mod+P で 表示するモニターを切り替える (メインのみ → 両方 → サブのみ)
;; ;; 出力名は起動ログの "output NAME added" で分かる。起動時にメインだけ点けるなら :main。
;; (setf *main-output* "DP-1" *second-output* "HDMI-A-1" *output-mode* :main)

;; ;; スクリーンショットの保存先 (strftime 書式。NIL ならクリップボードだけ)
;; (setf *screenshot-path* "~/Pictures/Screenshots/Screenshot from %Y-%m-%d %H-%M-%S.png")
