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

;;; ---- レンダラの作り直し
;;; NVIDIA では、サスペンドから復帰したあと、起動時に作ったアロケータのバッファをカーネルが受け付けなくなることがある
;;; (nvidia-modeset: "Invalid request parameters, planePitch or rmObjectSizeInBytes, passed during surface registration")。
;;; そうなると出力をいつまでも有効にできない。出力の有効化に失敗したら (と GPU リセットの lost で)、
;;; レンダラとアロケータを作り直して、もう一度試す (sway の handle_renderer_lost と同じ手順)。
;; ffi.lisp は reload されないので、ここで宣言する
(defwl "wlr_compositor_set_renderer" wlr-compositor-set-renderer :void (c :pointer) (r :pointer))
(defwl "wlr_allocator_destroy" wlr-allocator-destroy :void (a :pointer))
(defwl "wlr_renderer_destroy" wlr-renderer-destroy :void (r :pointer))
(defwl "wl_event_loop_add_idle" wl-event-loop-add-idle :pointer (loop :pointer) (fn :pointer) (data :pointer))

(defvar *compositor* nil "wlr_compositor*")
(defvar *renderer-lost-listener* nil)
(defvar *last-renderer-recreate* 0 "最後にレンダラを作り直した時刻 (秒)。作り直しを繰り返さないため")
(defvar *renderer-recreate-interval* 5 "この秒数以内には、レンダラを作り直さない")

(defun watch-renderer-lost ()
  (when *renderer-lost-listener* (remove-listener *renderer-lost-listener*))
  (setf *renderer-lost-listener*
        (add-listener (sig *renderer* +off-renderer-lost+)
                      (fn0 (log-line "clwwm: GPU reset (renderer lost)")
                           ;; レンダラの中から呼ばれるので、そこで壊さないよう、イベントループに戻ってから作り直す
                           (wl-event-loop-add-idle (wl-display-get-event-loop *display*)
                                                   (cffi:callback recreate-renderer-idle)
                                                   (cffi:null-pointer))))))

(defun recreate-renderer (&key force)
  "レンダラとアロケータを作り直し、全出力をそれで描くようにする。作り直したら T。
FORCE でなければ、*renderer-recreate-interval* 秒以内の 2 回目はしない。"
  (let ((now (now-seconds)))
    (when (or force (> (- now *last-renderer-recreate*) *renderer-recreate-interval*))
      (setf *last-renderer-recreate* now)
      (let* ((renderer (wlr-renderer-autocreate *backend*))
             (allocator (and (not (cffi:null-pointer-p renderer))
                             (wlr-allocator-autocreate *backend* renderer))))
        (cond
          ((or (cffi:null-pointer-p renderer) (null allocator) (cffi:null-pointer-p allocator))
           (log-line "clwwm: re-creating the renderer failed")
           (when (and allocator (cffi:null-pointer-p allocator)) (wlr-renderer-destroy renderer))
           nil)
          (t
           (let ((old-renderer *renderer*) (old-allocator *allocator*))
             (when *renderer-lost-listener*
               (remove-listener *renderer-lost-listener*)
               (setf *renderer-lost-listener* nil))
             (setf *renderer* renderer *allocator* allocator)
             (when *compositor* (wlr-compositor-set-renderer *compositor* renderer))
             (dolist (m *all-monitors*)
               (when (mon-output m)
                 (wlr-output-init-render (mon-output m) allocator renderer)))
             (wlr-allocator-destroy old-allocator)
             (wlr-renderer-destroy old-renderer)
             (watch-renderer-lost)
             (log-line "clwwm: renderer re-created")
             t)))))))

(cffi:defcallback recreate-renderer-idle :void ((data :pointer))
  (declare (ignore data))
  (handler-case (recreate-renderer :force t)
    (error (e) (format *error-output* "~&clwwm: re-creating the renderer: ~a~%" e))))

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
      ((not (or (enable-output output)
                ;; サスペンド復帰後など、アロケータのバッファが通らなくなっていることがある
                (and (recreate-renderer)
                     (progn (log-line "clwwm: output ~a: retrying with a new renderer" (mon-name m))
                            (enable-output output)))))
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
      (destroy-layer-surfaces-on output)
      (when *monitors*
        (dolist (w (copy-list *windows*))
          (when (equal (win-mon w) (mon-name m))
            (move-to-monitor w (first *monitors*)))))
      (wlr-scene-output-destroy (mon-scene-output m))
      (setf (mon-scene-output m) nil)
      ;; レイアウトから外すと wl_output グローバルも消え、クライアント (bar など) が
      ;; そのモニターを片付ける。
      (wlr-output-layout-remove *output-layout* output)
      (disable-output output)
      (log-line "clwwm: output ~a off" (mon-name m)))))

;;; ---- 出力の切り替え (Mod+P): メインのみ -> 両方 -> サブのみ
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
       (when (mon-frame-listener m) (remove-listener (mon-frame-listener m)))
       (setf (mon-frame-listener m) nil (mon-scene-output m) nil
             (mon-active m) nil (mon-output m) nil
             *all-monitors* (remove m *all-monitors*))
       (refresh-monitors)
       (destroy-layer-surfaces-on output)
       (arrange-layers)))
    (apply-output-mode)))

;;; ---------------------------------------------------------------- toplevel
(defun make-borders (container)
  (loop repeat 4
        collect (color-array *border-color-unfocused*
                             (lambda (c) (wlr-scene-rect-create container 0 0 c)))))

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
              (fn0 (when (cffi:mem-ref base :bool +off-xdg-surface-initial-commit+)
                     (wlr-xdg-toplevel-set-size toplevel 0 0))))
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
              (fn0 (when (win-mapped w) (begin-grab w :resize)))))
       (lambda ()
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
:auto なら実機 (Wayland / X11 の中でない) のときだけ渡す。ネスト実行が、実機のセッションの環境を上書きしないため。
T なら常に、NIL なら渡さない。")

(defvar *session-target* "clwwm-session.target"
  "環境を渡したあとに systemd --user で起動するターゲット。graphical-session.target を BindsTo するもの
(niri の niri.service にあたる。xdg-desktop-portal などは graphical-session.target が動いていないと起動しない)。
NIL なら起動しない。ユニットがなければログに出すだけ。")

(defun export-session-environment (nested)
  "systemd --user と D-Bus の起動環境へ、このセッションの環境変数を渡し、*session-target* を起動する。
NESTED は *nested* (ネスト実行か)。"
  (when (if (eq *export-session-environment* :auto) (not nested) *export-session-environment*)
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
    (setf *compositor* (wlr-compositor-create *display* 6 *renderer*))
    (watch-renderer-lost)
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
    (ensure-lock-tree)                  ; 画面ロック: いちばん上
    (let ((xdg-shell (wlr-xdg-shell-create *display* 3))
          (deco-mgr (wlr-xdg-decoration-manager-v1-create *display*)))
      (setf *seat* (wlr-seat-create *display* "seat0"))
      (setup-cursor)
      (setup-pointer-constraints)
      (setup-session-lock)
      (add-listener (sig *backend* +off-backend-new-output+) #'handle-new-output)
      (add-listener (sig *backend* +off-backend-new-input+) #'handle-new-input)
      (add-listener (sig xdg-shell +off-xdg-shell-new-toplevel+) #'handle-new-toplevel)
      (add-listener (sig xdg-shell +off-xdg-shell-new-popup+) #'handle-new-popup)
      (add-listener (sig (wlr-layer-shell-v1-create *display* 4) +off-layer-shell-new-surface+)
                    #'handle-new-layer-surface)
      (add-listener (sig deco-mgr +off-decoration-manager-new+) #'handle-new-decoration))
    (let ((socket (wl-display-add-socket-auto *display*)))
      (unless socket (error "failed to add wayland socket"))
      (unless (wlr-backend-start *backend*) (error "wlr_backend_start failed"))
      (setenv "WAYLAND_DISPLAY" socket)
      (setenv "XDG_SESSION_TYPE" "wayland")
      (setenv "XDG_CURRENT_DESKTOP" "clwwm")
      (export-session-environment *nested*)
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
