;;;; ~/.config/clwwm/init.lisp の例 (パッケージは clwwm。コンポジタ起動時に読まれる)
;;;;
;;;; 実行中でも REPL (M-x slime-connect localhost 4005) から同じ式を評価すれば反映される。

(in-package #:clwwm)

;;; --- 基本設定
(setf *terminal* "ghostty --gtk-single-instance=false"
      *gap* 10
      *border* 3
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
(bind "Mod+b" (lambda () (spawn "firefox")) "Firefox を開く")
;; 外部のランチャーを使うなら、組み込みのランチャー (Mod+space) を置き換える
;; (bind "Mod+space" (lambda () (spawn "fuzzel")) "ランチャーを開く")
;; 不要な既定バインドを外す
;; (unbind "Mod+o")

;;; --- コマンド: ランチャー (Mod+space) から名前で実行できる。先頭の文字列は一覧に出す説明
(defcmd neko ()
  "猫を出す / しまう"
  (toggle-neko))

;;; --- ウィンドウルール (app-id / タイトルの部分一致)
(add-rule :app-id "pavucontrol" :floating t)
(add-rule :title "Picture-in-Picture" :floating t)
;; 任意の処理: (add-rule :app-id "foo" :fn (lambda (w) ...))

;;; --- 猫: カーソルを追いかける (oneko)。実行中は上の neko コマンドか、Mod+: の入力欄の (toggle-neko) で出し入れできる
;; (push 'show-neko *startup-hooks*)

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

;;; --- X11 アプリ: xwayland-satellite を起動して DISPLAY を設定する (clwwm は XWayland を持たない)
;; ;; 他の起動フックより先に (一番上に) 書く。DISPLAY は起動後 (バックエンド作成のあと) に設定する。先に設定すると wlroots が X11 バックエンドを選んでしまう
;; (push (lambda () (setenv "DISPLAY" ":1") (spawn "xwayland-satellite :1")) *startup-hooks*)

;;; --- ログイン画面 (greetd など) から起動したとき用: ./a は CLWWM_SRC を渡すので、それがないときだけ
;;; ソースの場所 (Mod+Shift+r の reload が読む) とログファイルを決める。
;;; ログの詳しさは実行中でも (set-log-level :debug) で変えられる (Mod+: の入力欄から)。
(unless (sb-ext:posix-getenv "CLWWM_SRC")
  (setf *source-dir* (merge-pathnames "dev/clwwm/src/" (user-homedir-pathname))
        *log-file* (merge-pathnames ".local/state/clwwm/clwwm.log" (user-homedir-pathname))))

;;; --- マウスカーソル: テーマとサイズ。実行中は (set-cursor-theme "名前" サイズ) で変えられる (Mod+: の入力欄から)
;;; 省略すると XCURSOR_THEME / XCURSOR_SIZE (無ければ 24) に従う。
;; (setf *cursor-theme* "Bibata-Modern-Ice"
;;       *cursor-size* 24)

;;; --- マウスカーソルの速さ: 移動量にかける倍率 (既定 1.0 = 等倍)
;; (setf *pointer-speed* 1.25d0)
