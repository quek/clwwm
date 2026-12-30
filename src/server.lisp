;;;; コンポジタ本体: 出力、xdg-shell (toplevel / popup)、装飾、起動
(in-package #:clwwm)

;;; ---------------------------------------------------------------- 出力
(defun output-name (output)
  (cffi:foreign-string-to-lisp (cffi:mem-ref output :pointer +off-output-name+)))

(defun log-line (control &rest args)
  "コンソールに 1 行出す (実機で TTY から起動したときの診断用)。"
  (apply #'format t control args)
  (terpri)
  (finish-output))

(defun commit-output-state (output fn)
  "空の output state に FN で設定を積み、OUTPUT にコミットする。"
  (cffi:with-foreign-object (state :uint8 +sizeof-output-state+)
    (wlr-output-state-init state)
    (funcall fn state)
    (prog1 (wlr-output-commit-state output state)
      (wlr-output-state-finish state))))

(defun enable-output (output)
  "OUTPUT を有効にする。まず推奨モードで、だめならモード指定なしで試す。成功したら T。"
  (flet ((try (use-mode)
           (commit-output-state
            output
            (lambda (state)
              (wlr-output-state-set-enabled state t)
              (when use-mode
                (let ((mode (wlr-output-preferred-mode output)))
                  (unless (cffi:null-pointer-p mode)
                    (wlr-output-state-set-mode state mode))))))))
    (or (try t) (try nil))))

(defun disable-output (output)
  (commit-output-state output (lambda (state) (wlr-output-state-set-enabled state nil))))

(defun refresh-monitors ()
  "*monitors* を、使っているモニターだけにして作り直す。選択中のモニターも直す。"
  (setf *monitors* (remove-if-not #'mon-active *all-monitors*))
  (unless (member *selmon* *monitors*)
    (setf *selmon* (first *monitors*))))

(defun destroy-layer-surfaces-on (output)
  (dolist (ls (copy-list *lsurfaces*))
    (when (cffi:pointer-eq (ls-output ls) output)
      (wlr-layer-surface-v1-destroy (ls-surface ls)))))

(defun activate-monitor (m)
  "M の出力を有効にして、レイアウト (= 画面) に加える。成功したら T。"
  (let ((output (mon-output m)))
    (cond
      ((mon-active m) t)
      ((not (enable-output output))
       (log-line "clwwm: output ~a: failed to enable (modeset commit rejected)" (mon-name m))
       nil)
      (t
       (let* ((layout-output (wlr-output-layout-add-auto *output-layout* output))
              (scene-output (wlr-scene-output-create *scene* output)))
         (wlr-scene-output-layout-add-output *scene-layout* layout-output scene-output)
         (setf (mon-scene-output m) scene-output
               (mon-usable m) nil
               (mon-active m) t
               (mon-frame-listener m)
               (add-listener (sig output +off-output-frame+)
                             (fn0 (wlr-scene-output-commit scene-output (cffi:null-pointer))
                                  (cffi:with-foreign-object (ts :long 2)
                                    (clock-monotonic-timespec ts)
                                    (wlr-scene-output-send-frame-done scene-output ts))))))
       (refresh-monitors)
       (restore-displaced-windows m)
       (log-line "clwwm: output ~a added" (mon-name m))
       t))))

(defun deactivate-monitor (m)
  "M を画面から外す (出力は接続されたまま)。ウィンドウは残りのモニターへ移す。"
  (when (mon-active m)
    (let ((output (mon-output m)))
      (setf (mon-active m) nil)
      (remove-listener (mon-frame-listener m))
      (setf (mon-frame-listener m) nil)
      (refresh-monitors)
      ;; ウィンドウは、ほかに arrange が走るより前に移す。先に走ると (たとえばバーを片付けたときに)、
      ;; M のウィンドウは元の場所を覚える前に、残りのモニターのフレームへ入れられてしまう
      (when *monitors*
        (displace-windows m (first *monitors*)))
      (destroy-layer-surfaces-on output)
      (wlr-scene-output-destroy (mon-scene-output m))
      (setf (mon-scene-output m) nil)
      ;; レイアウトから外すと wl_output グローバルも消え、クライアント (bar など) が
      ;; そのモニターを片付ける。
      (wlr-output-layout-remove *output-layout* output)
      (disable-output output)
      (log-line "clwwm: output ~a off" (mon-name m)))))

;;; ---- 出力の切り替え (Mod+Alt+P): メインのみ -> 両方 -> サブのみ
(defvar *main-output* nil "メインの出力名 (例: \"DP-3\")。NIL なら最初に接続されたもの")
(defvar *second-output* nil "サブの出力名。NIL ならメイン以外で最初に接続されたもの")
(defvar *output-mode* nil "NIL (全部使う) / :main / :both / :second。接続のたびに適用される。")

(defun main-and-second ()
  (let* ((all *all-monitors*)
         (main (or (find *main-output* all :key #'mon-name :test #'equal) (first all)))
         (second (or (find *second-output* (remove main all) :key #'mon-name :test #'equal)
                     (first (remove main all)))))
    (values main second)))

(defun wanted-monitors ()
  "*output-mode* で使うべきモニター。接続されていれば最低 1 つは返す。"
  (multiple-value-bind (main second) (main-and-second)
    (let ((wanted (case *output-mode*
                    (:main (list main))
                    (:second (list (or second main)))
                    (t *all-monitors*))))
      (remove nil wanted))))

(defun apply-output-mode ()
  (let ((wanted (wanted-monitors)))
    ;; 先に点けてから消す (使っているモニターが常に 1 つはあるように)
    (dolist (m wanted) (activate-monitor m))
    (dolist (m (copy-list *all-monitors*))
      (unless (member m wanted) (deactivate-monitor m)))
    (arrange-layers)))

(defun set-output-mode (mode)
  "MODE: :main / :both / :second / NIL"
  (log-line "output mode ~a -> ~a" *output-mode* mode)
  (setf *output-mode* mode)
  (apply-output-mode)
  mode)

(defun cycle-output-mode ()
  (set-output-mode (case *output-mode* (:main :both) (:both :second) (:second :main) (t :second))))

;; 出力の接続 (起動時、サスペンド復帰時、VT 復帰時) は、wlroots が全コネクタを走査して 1 つずつ通知してくる。
;; 1 つ届くたびに出力モードを適用すると、まだ揃っていないうちに「使わないモニター」を一度点けてすぐ消すことになる
;; (例: :second で DP-2 が先に届くと、DP-2 を点け、DP-3 が届いたところで消す)。
;; NVIDIA では、復帰直後のこのモード設定の繰り返しでドライバがおかしくなり、2 回目の復帰で画面が戻らなくなった。
;; そこで、通知が出揃ってから (イベントループが空いたときに) 1 回だけ適用する。
;; ffi.lisp は reload されないので、ここで宣言する
(defwl "wl_event_loop_add_idle" wl-event-loop-add-idle :pointer (loop :pointer) (fn :pointer) (data :pointer))

(defvar *output-mode-pending* nil "出力モードの適用を予約済みか")

(cffi:defcallback apply-output-mode-idle :void ((data :pointer))
  (declare (ignore data))
  (setf *output-mode-pending* nil)
  (handler-case (apply-output-mode)
    (error (e) (format *error-output* "~&clwwm: applying the output mode: ~a~%" e))))

(defun schedule-apply-output-mode ()
  (unless *output-mode-pending*
    (setf *output-mode-pending* t)
    (wl-event-loop-add-idle (wl-display-get-event-loop *display*) (cffi:callback apply-output-mode-idle)
                            (cffi:null-pointer))))

;; 出力が消えたとき (サスペンドや VT 切り替えでは全部まとめて消える) も、1 つ消えるたびに配置し直すと、
;; 先に消えたモニターのウィンドウが、まだ残っているモニターのフレームへ移されてしまう。
;; これも、消え終わってから 1 回だけ配置し直す (予約中は arrange / arrange-layers が何もしない。*arrange-pending* は wm.lisp)。

(cffi:defcallback arrange-layers-idle :void ((data :pointer))
  (declare (ignore data))
  (setf *arrange-pending* nil)
  (handler-case (arrange-layers)
    (error (e) (format *error-output* "~&clwwm: arranging: ~a~%" e))))

(defun schedule-arrange-layers ()
  (unless *arrange-pending*
    (setf *arrange-pending* t)
    (wl-event-loop-add-idle (wl-display-get-event-loop *display*) (cffi:callback arrange-layers-idle)
                            (cffi:null-pointer))))

(defun handle-new-output (output)
  (unless (wlr-output-init-render output *allocator* *renderer*)
    (log-line "clwwm: output ~a: failed to initialize rendering" (output-name output))
    (return-from handle-new-output))
  (let* ((name (output-name output))
         (m (or (gethash name *monitor-table*)
                (setf (gethash name *monitor-table*) (make-mon :name name)))))
    (setf (mon-output m) output (mon-active m) nil (mon-frame-listener m) nil
          *all-monitors* (append (remove m *all-monitors*) (list m)))
    (listen-until-destroy
     (sig output +off-output-destroy+)
     (list (cons (sig output +off-output-request-state+)
                 (lambda (event)
                   (wlr-output-commit-state
                    output (cffi:mem-ref event :pointer +off-event-request-state-state+))
                   (arrange-layers))))
     (lambda ()
       (log-line "clwwm: output ~a removed" name)
       (ui-modal-close)                 ; そのモニターに出していたかもしれない画面は閉じる
       (when (mon-frame-listener m) (remove-listener (mon-frame-listener m)))
       (setf (mon-frame-listener m) nil (mon-scene-output m) nil
             (mon-active m) nil (mon-output m) nil
             *all-monitors* (remove m *all-monitors*))
       (refresh-monitors)
       (destroy-layer-surfaces-on output)
       (schedule-arrange-layers)))
    (schedule-apply-output-mode)))

;;; ---------------------------------------------------------------- ウィンドウのアイコン (xdg-toplevel-icon-v1)
;; 受け取って持っておくだけで、まだどこにも表示しない。
;; ffi.lisp は reload されないので、ここで宣言する
(defwl "wlr_xdg_toplevel_icon_manager_v1_create" wlr-xdg-toplevel-icon-manager-v1-create :pointer
  (d :pointer) (version :uint32))
(defwl "wlr_xdg_toplevel_icon_v1_ref" wlr-xdg-toplevel-icon-v1-ref :pointer (icon :pointer))
(defwl "wlr_xdg_toplevel_icon_v1_unref" wlr-xdg-toplevel-icon-v1-unref :void (icon :pointer))

;; win 構造体のスロットは reload では増やせないので、別の表に持つ
(defvar *toplevel-icons* (make-hash-table :test 'eql)
  "wlr_xdg_toplevel のアドレス -> wlr_xdg_toplevel_icon_v1 (参照を 1 つ持っている)。アイコンのないものは載せない。")

(defun set-toplevel-icon (toplevel icon)
  "TOPLEVEL のアイコンを ICON にする (NULL なら、なしに戻す)。前のアイコンの参照は手放す。"
  (let* ((key (cffi:pointer-address toplevel))
         (old (gethash key *toplevel-icons*)))
    ;; 同じアイコンがもう一度来ても途中で解放されないよう、先に新しい方を参照する
    (if (cffi:null-pointer-p icon)
        (remhash key *toplevel-icons*)
        (setf (gethash key *toplevel-icons*) (wlr-xdg-toplevel-icon-v1-ref icon)))
    (when old (wlr-xdg-toplevel-icon-v1-unref old))))

(defun handle-set-icon (event)
  (set-toplevel-icon (cffi:mem-ref event :pointer +off-set-icon-event-toplevel+)
                     (cffi:mem-ref event :pointer +off-set-icon-event-icon+)))

;;; ---------------------------------------------------------------- toplevel
(defun make-borders (container)
  ;; 8 本: 四隅それぞれの横棒と縦棒 (place-border-rects)
  (loop repeat 8
        collect (color-array *border-color-unfocused*
                             (lambda (c) (wlr-scene-rect-create container 0 0 c)))))

;; win 構造体のスロットは reload では増やせないので、別の表に持つ
(defvar *refused-sizes* (make-hash-table :test 'eq :weakness :key)
  "win -> 最後に送り直したときの (実際の幅 高さ 割り当てた幅 高さ)。割り当てどおりになったら消す。")

(defun enforce-tiled-size (w)
  "フレームに入っている (または全画面の) W が、割り当てと違う大きさで commit してきたら、configure を送り直す。
クライアントは configure に従ったあとでも自分で大きさを変えられる (Vivaldi のポップアップウィンドウは幅だけ元に戻る)。
放っておくと、フォーカスの変化などで次の configure が届くまで、フレームの一部にしか描かれない。
端末のように文字単位に丸めるクライアントは割り当てどおりにならないので、同じ食い違いには 1 度しか送らない。
浮動ウィンドウの大きさは、クライアントが自分で変えてよい。"
  (when (and (win-mapped w) (win-sent-w w) (win-sent-h w)
             (or (win-fullscreen w) (not (win-floating w))))
    (let* ((geometry (cffi:inc-pointer (win-base w) +off-xdg-surface-geometry+))
           (state (list (cffi:mem-aref geometry :int 2) (cffi:mem-aref geometry :int 3)
                        (win-sent-w w) (win-sent-h w))))
      (cond ((and (= (first state) (third state)) (= (second state) (fourth state)))
             (remhash w *refused-sizes*))
            ((not (equal state (gethash w *refused-sizes*)))
             (setf (gethash w *refused-sizes*) state)
             (wlr-xdg-surface-schedule-configure (win-base w)))))))

(defun handle-new-toplevel (toplevel)
  (let* ((base (cffi:mem-ref toplevel :pointer +off-toplevel-base+))
         (surface (cffi:mem-ref base :pointer +off-xdg-surface-surface+))
         (container (wlr-scene-tree-create *windows-tree*))
         (borders (make-borders container))
         (tree (wlr-scene-xdg-surface-create container base))
         (w (make-win :toplevel toplevel :base base :surface surface
                      :container container :tree tree :borders borders)))
    (setf (cffi:mem-ref base :pointer +off-xdg-surface-data+) tree)
    (setf (gethash (cffi:pointer-address container) *container-table*) w)
    (flet ((initialized-p () (cffi:mem-ref base :bool +off-xdg-surface-initialized+)))
      (listen-until-destroy
       (sig toplevel +off-toplevel-destroy+)
       (list
        ;; 最初の commit に configure を返さないとクライアントが表示されない
        (cons (sig surface +off-surface-commit+)
              (fn0 (if (cffi:mem-ref base :bool +off-xdg-surface-initial-commit+)
                       (wlr-xdg-toplevel-set-size toplevel 0 0)
                       (enforce-tiled-size w))))
        (cons (sig surface +off-surface-map+)
              (fn0 ;; ダイアログ (親あり) は浮動にする
                   (unless (cffi:null-pointer-p (cffi:mem-ref toplevel :pointer +off-toplevel-parent+))
                     (setf (win-floating w) t))
                   (manage-window w)
                   (when (cffi:mem-ref toplevel :bool +off-toplevel-requested-fullscreen+)
                     (set-fullscreen w t))))
        (cons (sig surface +off-surface-unmap+) (fn0 (unmanage-window w)))
        (cons (sig toplevel +off-toplevel-request-fullscreen+)
              (fn0 (when (initialized-p)
                     (if (win-mapped w)
                         (set-fullscreen w (cffi:mem-ref toplevel :bool +off-toplevel-requested-fullscreen+))
                         (wlr-xdg-surface-schedule-configure base)))))
        (cons (sig toplevel +off-toplevel-request-minimize+)
              (fn0 (log-line "minimize requested by ~a" (win-app-id w))))
        (cons (sig toplevel +off-toplevel-request-maximize+)
              (fn0 (when (initialized-p) (wlr-xdg-surface-schedule-configure base))))
        (cons (sig toplevel +off-toplevel-request-move+)
              (fn0 (when (win-mapped w) (begin-grab w :move))))
        (cons (sig toplevel +off-toplevel-request-resize+)
              (lambda (event)
                (when (win-mapped w) (begin-grab w :resize (resize-event-direction event))))))
       (lambda ()
         (set-toplevel-icon toplevel (cffi:null-pointer))
         (unmanage-window w)
         (remhash (cffi:pointer-address container) *container-table*)
         (wlr-scene-node-destroy container))))))

;;; ---------------------------------------------------------------- popup
(defun handle-new-popup (popup)
  (let* ((parent-surface (cffi:mem-ref popup :pointer +off-popup-parent+))
         ;; layer-shell の popup は親が未設定 (layer surface 側の new_popup で扱う)
         (parent-xdg (if (cffi:null-pointer-p parent-surface)
                         (cffi:null-pointer)
                         (wlr-xdg-surface-try-from-wlr-surface parent-surface))))
    (unless (cffi:null-pointer-p parent-xdg)
      (attach-popup popup (cffi:mem-ref parent-xdg :pointer +off-xdg-surface-data+)))))

;;; ---------------------------------------------------------------- サーバ装飾
(defun handle-new-decoration (deco)
  ;; set_mode は surface が initialized になってから (wlroots 0.19 は assert する)。
  ;; 最初の commit 時にサーバサイド装飾 (= クライアントは枠を描かない) を要求する。
  (let* ((toplevel (cffi:mem-ref deco :pointer +off-decoration-toplevel+))
         (base (cffi:mem-ref toplevel :pointer +off-toplevel-base+))
         (surface (cffi:mem-ref base :pointer +off-xdg-surface-surface+))
         (alive t))
    (flet ((force ()
             (when (and alive (cffi:mem-ref base :bool +off-xdg-surface-initialized+))
               (wlr-xdg-toplevel-decoration-v1-set-mode deco +decoration-server-side+))))
      (listen-until-destroy
       (sig deco +off-decoration-destroy+)
       (list (cons (sig surface +off-surface-commit+)
                   (fn0 (when (cffi:mem-ref base :bool +off-xdg-surface-initial-commit+) (force))))
             (cons (sig deco +off-decoration-request-mode+) (fn0 (force))))
       (lambda () (setf alive nil))))))

;;; ---------------------------------------------------------------- 起動
(defun make-background ()
  ;; &scene->tree は scene の先頭と同じアドレス
  (color-array *background-color*
               (lambda (c) (wlr-scene-rect-create *scene* 8192 8192 c))))

(defvar *client-max-buffer-size* (* 1024 1024)
  "クライアントへ送るイベントをためておける量 (バイト)。これを超えるとそのクライアントとの接続を切る。起動時だけ効く。")

(defvar *nested* nil "起動時にすでに Wayland / X11 の中にいた (ネスト実行) とき T。")

(defun decide-mod ()
  "Mod キーを決める。CLWWM_MOD で指定、なければネスト実行 (Wayland/X11 の中) なら Alt、実機なら Logo。"
  (let ((env (sb-ext:posix-getenv "CLWWM_MOD")))
    (setf *nested* (and (or (sb-ext:posix-getenv "WAYLAND_DISPLAY") (sb-ext:posix-getenv "DISPLAY")) t))
    (setf *mod*
          (cond ((and env (string-equal env "alt")) +mod-alt+)
                ((and env (member env '("logo" "super") :test #'string-equal)) +mod-logo+)
                ((or (sb-ext:posix-getenv "WAYLAND_DISPLAY") (sb-ext:posix-getenv "DISPLAY")) +mod-alt+)
                (t +mod-logo+)))))

(defun setenv (name value)
  (cffi:foreign-funcall "setenv" :string name :string value :int 1 :int))

(defvar *export-session-environment* :auto
  "起動時に WAYLAND_DISPLAY / XDG_CURRENT_DESKTOP / XDG_SESSION_TYPE を systemd --user と D-Bus の起動環境へ渡すか。
ポータル (OBS の画面共有など) がこの環境を見て clwwm のセッションを判断する。
:auto なら実機 (DRM バックエンドで、ログインセッションを持つ) のときだけ渡す。ネスト実行や headless での
テストが、実機のセッションの環境を上書きしないため (上書きされると、テストを終えたあとポータルが繋がらなくなる)。
T なら常に、NIL なら渡さない。")

(defvar *session-target* "clwwm-session.target"
  "環境を渡したあとに systemd --user で起動するターゲット。graphical-session.target を BindsTo するもの
(niri の niri.service にあたる。xdg-desktop-portal などは graphical-session.target が動いていないと起動しない)。
NIL なら起動しない。ユニットがなければログに出すだけ。")

(defun export-session-environment ()
  "systemd --user と D-Bus の起動環境へ、このセッションの環境変数を渡し、*session-target* を起動する。"
  (when (if (eq *export-session-environment* :auto)
            (and *session* (not (cffi:null-pointer-p *session*)))
            *export-session-environment*)
    (let ((vars "WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE"))
      (handler-case
          (sb-ext:run-program
           "sh" (list "-c" (format nil "systemctl --user import-environment ~a && ~
dbus-update-activation-environment --systemd ~a~@[ && systemctl --user start ~a~]"
                                   vars vars *session-target*))
           :search t :wait nil :input nil :output nil :error nil)
        (error (e) (format t "clwwm: exporting the session environment failed: ~a~%" e))))))

(defvar *log-level* nil


  "wlroots のログの詳しさ: :silent / :error / :info / :debug。NIL なら CLWWM_DEBUG があれば :debug、なければ :info。
実行中でも (set-log-level :debug) で変えられる (Mod+: の入力欄からでも)。")
(defvar *log-file* nil
  "ログ (標準出力と標準エラー) の出力先ファイル。NIL ならそのまま (端末 / ログイン画面ならジャーナル)。
init.lisp で設定すれば起動時から、実行中なら (log-to-file \"/path\") で切り替えられる。")

(defun set-log-level (level)
  "wlroots のログの詳しさを今すぐ変える。LEVEL: :silent / :error / :info / :debug。"
  (let ((n (ecase level (:silent 0) (:error 1) (:info 2) (:debug 3))))
    (wlr-log-init n (cffi:null-pointer))
    (setf *log-level* level)))

(defun log-to-file (path)
  "以後のログ (標準出力と標準エラー) を PATH へ追記する。"
  (let* ((path (namestring (merge-pathnames path)))
         (fd (progn (ensure-directories-exist path)
                    (cffi:foreign-funcall "open" :string path :int #x441 :int #o644 :int))))
    (when (minusp fd) (error "ログファイルを開けない: ~a" path))
    (finish-output)
    (cffi:foreign-funcall "dup2" :int fd :int 1 :int)
    (cffi:foreign-funcall "dup2" :int fd :int 2 :int)
    (cffi:foreign-funcall "close" :int fd :int)
    (setf *log-file* path)))

(defun apply-log-settings ()
  (when *log-file* (log-to-file *log-file*))
  (set-log-level (or *log-level* (if (sb-ext:posix-getenv "CLWWM_DEBUG") :debug :info))))

(defvar *direct-scanout* t
  "NIL なら、全画面ウィンドウの直接スキャンアウトを使わない。NVIDIA で全画面が真っ黒になるとき NIL にする
(init.lisp で (setf *direct-scanout* nil))。起動時だけ効く。")

(defun enable-explicit-sync ()
  "wp_linux_drm_syncobj_v1 (explicit sync) を公開する。NVIDIA では、これがないと
Chromium 系 (Vivaldi など) の描画がちらつく。レンダラとバックエンドが対応しているときだけ。"
  (let ((fd (wlr-renderer-get-drm-fd *renderer*)))
    (when (and (>= fd 0)
               (cffi:mem-ref *renderer* :bool +off-renderer-timeline+)
               (cffi:mem-ref *backend* :bool +off-backend-timeline+))
      (wlr-linux-drm-syncobj-manager-v1-create *display* 1 fd)
      (log-line "explicit sync enabled"))))

(defun main ()
  ;; CLWWM_DEBUG=1 で wlroots のデバッグログ (DRM のコミット / page-flip など) も出す
  (apply-log-settings)
  (decide-mod)
  (install-default-bindings)
  (load-user-config)
  (apply-log-settings)                  ; init.lisp の *log-level* / *log-file* を反映
  (setf *xkb-context* (xkb-context-new 0))
  (setf *display* (wl-display-create))
  ;; クライアントへ送るイベントをためる量の上限。libwayland の既定 (4KB) では、アプリが少し固まっている間に
  ;; ポインタの動きなどで溢れ、そのアプリとの接続が切られてしまう (OBS が落ちた)。
  ;; 新しく繋ぐクライアントから効く
  (wl-display-set-default-max-buffer-size *display* *client-max-buffer-size*)
  (let ((loop (wl-display-get-event-loop *display*)))
    (cffi:with-foreign-object (session-out :pointer)
      (setf (cffi:mem-ref session-out :pointer) (cffi:null-pointer))
      (setf *backend* (wlr-backend-autocreate loop session-out)
            *session* (cffi:mem-ref session-out :pointer)))
    (when (cffi:null-pointer-p *backend*) (error "wlr_backend_autocreate failed"))
    (setf *renderer* (wlr-renderer-autocreate *backend*))
    (when (cffi:null-pointer-p *renderer*) (error "wlr_renderer_autocreate failed"))
    (wlr-renderer-init-wl-display *renderer* *display*)
    (setf *allocator* (wlr-allocator-autocreate *backend* *renderer*)
          *scene* (progn (unless *direct-scanout* (setenv "WLR_SCENE_DISABLE_DIRECT_SCANOUT" "1"))
                         (wlr-scene-create))
          *output-layout* (wlr-output-layout-create *display*)
          *scene-layout* (wlr-scene-attach-output-layout *scene* *output-layout*))
    (enable-explicit-sync)
    (wlr-compositor-create *display* 6 *renderer*)
    (wlr-subcompositor-create *display*)
    (wlr-data-device-manager-create *display*)
    (wlr-primary-selection-v1-device-manager-create *display*)
    (wlr-viewporter-create *display*)
    ;; xdg-activation: クライアントが「自分を前面に出して」と頼む (Wine の復帰、リンクを開くブラウザなど)
    (let ((act (wlr-xdg-activation-v1-create *display*)))
      (add-listener (sig act +off-activation-request-activate+)
                    (lambda (event)
                      (let* ((surface (cffi:mem-ref event :pointer +off-activate-event-surface+))
                             (w (find-if (lambda (w) (and (win-mapped w) (cffi:pointer-eq (win-surface w) surface)))
                                         *windows*)))
                        (log-line "activation requested by ~a" (and w (win-app-id w)))
                        (when w (focus-and-show w))))))
    (wlr-single-pixel-buffer-manager-v1-create *display*)
    (wlr-screencopy-manager-v1-create *display*)
    ;; xdg-foreign: 別のプロセス (や接続) のウィンドウを親にできる (daw_01 のプラグインエディタなど)。
    ;; 親が付いたウィンドウはダイアログと同じく浮動になり、親より前に出る
    (let ((registry (wlr-xdg-foreign-registry-create *display*)))
      (wlr-xdg-foreign-v1-create *display* registry)
      (wlr-xdg-foreign-v2-create *display* registry))
    (wlr-data-control-manager-v1-create *display*)
    (wlr-xdg-output-manager-v1-create *display* *output-layout*)
    (let ((vk (wlr-virtual-keyboard-manager-v1-create *display*))
          (vp (wlr-virtual-pointer-manager-v1-create *display*)))
      (add-listener (sig vk +off-vkbd-manager-new+)
                    (lambda (kb) (add-keyboard kb :virtual t)))
      (add-listener (sig vp +off-vptr-manager-new+)
                    (lambda (event)
                      (add-pointer (cffi:mem-ref event :pointer +off-vptr-event-new-pointer+)))))
    (setup-ime)
    (make-background)
    ;; 下から: background / bottom / ウィンドウ / top / overlay
    (setf (aref *layer-trees* +tree-background+) (wlr-scene-tree-create *scene*)
          (aref *layer-trees* +tree-bottom+) (wlr-scene-tree-create *scene*)
          *windows-tree* (wlr-scene-tree-create *scene*)
          (aref *layer-trees* +tree-top+) (wlr-scene-tree-create *scene*)
          (aref *layer-trees* +tree-overlay+) (wlr-scene-tree-create *scene*))
    (ensure-ui-tree)                    ; clwwm 自身が描く画面 (ウィンドウ選択など)
    (ensure-lock-tree)                  ; 画面ロック: いちばん上
    (let ((xdg-shell (wlr-xdg-shell-create *display* 3))
          (deco-mgr (wlr-xdg-decoration-manager-v1-create *display*)))
      (setf *seat* (wlr-seat-create *display* "seat0"))
      (setup-cursor)
      (setup-pointer-constraints)
      (setup-session-lock)
      (add-listener (sig *backend* +off-backend-new-output+) 'handle-new-output)
      (add-listener (sig *backend* +off-backend-new-input+) 'handle-new-input)
      (add-listener (sig xdg-shell +off-xdg-shell-new-toplevel+) 'handle-new-toplevel)
      (add-listener (sig xdg-shell +off-xdg-shell-new-popup+) 'handle-new-popup)
      (add-listener (sig (wlr-layer-shell-v1-create *display* 4) +off-layer-shell-new-surface+)
                    'handle-new-layer-surface)
      (add-listener (sig deco-mgr +off-decoration-manager-new+) 'handle-new-decoration)
      (add-listener (sig (wlr-xdg-toplevel-icon-manager-v1-create *display* 1) +off-icon-manager-set-icon+)
                    'handle-set-icon))
    (let ((socket (wl-display-add-socket-auto *display*)))
      (unless socket (error "failed to add wayland socket"))
      (unless (wlr-backend-start *backend*) (error "wlr_backend_start failed"))
      (setenv "WAYLAND_DISPLAY" socket)
      (setenv "XDG_SESSION_TYPE" "wayland")
      (setenv "XDG_CURRENT_DESKTOP" "clwwm")
      (export-session-environment)
      (format t "clwwm: listening on WAYLAND_DISPLAY=~a (Mod = ~a)~%" socket
              (mod-name))
      (finish-output)
      (start-repl-server loop)
      (run-startup-hooks)
      ;; SIGTERM/SIGHUP (DM や systemd からの終了) でも後始末を通す
      (dolist (sig (list sb-unix:sigterm sb-unix:sighup))
        (sb-sys:enable-interrupt sig (lambda (&rest args)
                                       (declare (ignore args))
                                       (when *display* (wl-display-terminate *display*)))))
      (unwind-protect
           ;; SBCL の浮動小数点トラップは wlroots / Mesa / pixman の中で SIGFPE になりうる
           (sb-int:with-float-traps-masked (:overflow :invalid :divide-by-zero :inexact)
             (wl-display-run *display*))
        (stop-repl-server)
        (wl-display-destroy-clients *display*)
        (remove-all-listeners)
        (wlr-backend-destroy *backend*)
        (wl-display-destroy *display*)
        (setf *display* nil)))))
