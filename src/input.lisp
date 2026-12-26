;;;; 入力: seat / キーボード / ポインタ / マウスによる移動・リサイズ
(in-package #:clwwm)

(defvar *xcursor-manager* nil)
(defvar *xkb-context* nil)
(defvar *keyboards* '())
(defvar *pointer-count* 0)
(defvar *swallowed-keys* '() "束縛で処理済みのキー (対応する release も握りつぶす)")

;; XKB 設定。設定ファイルから setf できる (NIL なら環境変数 XKB_DEFAULT_* / 既定)
(defvar *xkb-rules* nil)
(defvar *xkb-model* nil)
(defvar *xkb-layout* nil)
(defvar *xkb-variant* nil)
(defvar *xkb-options* nil)
(defvar *numlock* t
  "キーボードを認識したとき NumLock を on にするか (niri の keyboard { numlock } と同じ)。
init.lisp で (setf *numlock* nil) にすれば off のまま。")

(defvar *pointer-speed* 1.0d0
  "マウスカーソルの移動量にかける倍率 (1.0 で等倍)。init.lisp で (setf *pointer-speed* 1.5d0) などと変えられる。")

;; ffi.lisp は reload されないので、ここで宣言する
(defwl "xkb_keymap_mod_get_index" xkb-keymap-mod-get-index :uint32 (km :pointer) (name :string))
(defwl "wlr_keyboard_notify_modifiers" wlr-keyboard-notify-modifiers :void
  (kb :pointer) (depressed :uint32) (latched :uint32) (locked :uint32) (group :uint32))

(defun enable-numlock (kb keymap)
  "キーボード KB (KEYMAP を設定済み) の NumLock を locked にする。LED も wlroots が点ける。"
  (let ((idx (xkb-keymap-mod-get-index keymap "Mod2"))
        (mods (cffi:inc-pointer kb +off-keyboard-modifiers+)))
    (unless (= idx #xffffffff)          ; XKB_MOD_INVALID
      (wlr-keyboard-notify-modifiers
       kb
       (cffi:mem-aref mods :uint32 0) (cffi:mem-aref mods :uint32 1)
       (logior (cffi:mem-aref mods :uint32 2) (ash 1 idx))
       (cffi:mem-aref mods :uint32 3)))))

(declaim (type (integer 0 #x7fffffff) *repeat-rate*))
(defvar *repeat-rate* 25 "キーリピートの回数/秒 (0 ならリピートしない)。wlr_keyboard の int32 に渡す")

(defvar *repeat-delay* 600)

(defconstant +btn-left+ #x110)
(defconstant +btn-right+ #x111)
;; wl_keyboard.key_state / wl_pointer.button_state
(defconstant +state-released+ 0)
(defconstant +state-pressed+ 1)
;; wp_cursor_shape_manager_v1 の公開バージョン
(defconstant +cursor-shape-version+ 1)

;;; ---------------------------------------------------------------- seat
(defun update-capabilities ()
  (wlr-seat-set-capabilities
   *seat* (logior (if (plusp *pointer-count*) 1 0)
                  (if *keyboards* 2 0))))

(defun make-keymap ()
  (let ((names (cffi:foreign-alloc :pointer :count 5 :initial-element (cffi:null-pointer)))
        (strings '()))
    (unwind-protect
         (progn
           (loop for v in (list *xkb-rules* *xkb-model* *xkb-layout* *xkb-variant* *xkb-options*)
                 for i from 0
                 when v do (let ((s (cffi:foreign-string-alloc v)))
                             (push s strings)
                             (setf (cffi:mem-aref names :pointer i) s)))
           (xkb-keymap-new-from-names *xkb-context* names 0))
      (mapc #'cffi:foreign-string-free strings)
      (cffi:foreign-free names))))

(defun add-keyboard (dev &key virtual)
  "VIRTUAL なキーボード (wtype 等) は、クライアントが自分でキーマップを設定する。"
  (let ((kb dev)) ; wlr_keyboard の先頭は wlr_input_device
    (when virtual
      (ime-keyboard-added kb (wl-resource-get-client (cffi:mem-ref kb :pointer +off-vkbd-resource+))))
    (unless virtual
      (let ((keymap (make-keymap)))
        (wlr-keyboard-set-keymap kb keymap)
        (when *numlock* (enable-numlock kb keymap))
        (xkb-keymap-unref keymap))
      (wlr-keyboard-set-repeat-info kb *repeat-rate* *repeat-delay*))
    (listen-until-destroy
     (sig dev +off-input-device-destroy+)
     (list (cons (sig kb +off-keyboard-modifiers-signal+)
                 (fn0 (handle-modifiers kb)))
           (cons (sig kb +off-keyboard-key+)
                 (lambda (event) (handle-key kb event))))
     (lambda ()
       (ime-keyboard-removed kb)
       (setf *keyboards* (remove kb *keyboards* :test #'cffi:pointer-eq))
       ;; seat のキーボードが消えるデバイスだったら、残りの 1 つに付け替える。NULL のままだと、
       ;; そのあとに wl_keyboard を取ったクライアントは keymap をもらえず、modifiers で落ちる (slurp など)。
       ;; 物理キーボードを選ぶ (仮想キーボードは keymap が無いことがある)
       (when (and *keyboards* (cffi:pointer-eq (wlr-seat-get-keyboard *seat*) kb))
         (wlr-seat-set-keyboard *seat* (or (find-if-not #'virtual-keyboard-p *keyboards* :from-end t)
                                           (first (last *keyboards*)))))
       (update-capabilities)))
    ;; 仮想キーボードは、作られた時点では keymap が無い (クライアントがあとで設定する。
    ;; noctalia のように設定しないままのものもある)。keymap の無いキーボードを seat に付けると、
    ;; wlroots は全クライアントに keymap なし (NO_KEYMAP) を送ってしまう。仮想キーボードは、
    ;; キーや修飾キーを送ってきたとき (handle-key / handle-modifiers) に seat に付ける。
    (when (or (not virtual) (cffi:null-pointer-p (wlr-seat-get-keyboard *seat*)))
      (wlr-seat-set-keyboard *seat* kb))
    (push kb *keyboards*)
    (update-capabilities)))

(defun add-pointer (dev)
  (wlr-cursor-attach-input-device *cursor* dev)
  (incf *pointer-count*)
  (listen-until-destroy (sig dev +off-input-device-destroy+) '()
                        (lambda ()
                          (decf *pointer-count*)
                          (update-capabilities)))
  (update-capabilities))

(defun handle-new-input (dev)
  (case (cffi:mem-ref dev :int +off-input-device-type+)
    (#.+input-device-keyboard+ (add-keyboard dev))
    (#.+input-device-pointer+ (add-pointer dev))
    (t nil)))

;;; ---------------------------------------------------------------- キーボード
(defun kb-xkb-state (kb)
  "キーボードの xkb_state。キーマップ未設定なら NIL。"
  (let ((state (cffi:mem-ref kb :pointer +off-keyboard-xkb-state+)))
    (and (not (cffi:null-pointer-p state)) state)))

(defun key-sym (kb keycode)
  "修飾を考えた keysym (Shift+Tab なら ISO_Left_Tab)。KEYCODE は libinput の番号。"
  (let ((state (kb-xkb-state kb)))
    (if state (xkb-state-key-get-one-sym state (+ keycode 8)) 0)))

(defun key-text (kb keycode)
  "キーが打つ文字列 (UTF-8)。文字を打たないキーなら \"\"。"
  (let ((state (kb-xkb-state kb)))
    (if state
        (cffi:with-foreign-pointer (buf 64)
          (let ((n (xkb-state-key-get-utf8 state (+ keycode 8) buf 64)))
            (if (plusp n) (cffi:foreign-string-to-lisp buf :count n :encoding :utf-8) "")))
        "")))

(defun key-base-keysym (kb xkb-key)
  "修飾なし (level 0) の keysym。キーマップ未設定なら 0。"
  (let ((state (kb-xkb-state kb))
        (keymap (cffi:mem-ref kb :pointer +off-keyboard-keymap+)))
    (if (or (null state) (cffi:null-pointer-p keymap))
        0
        (let ((layout (xkb-state-key-get-layout state xkb-key)))
          (cffi:with-foreign-object (out :pointer)
            (let ((n (xkb-keymap-key-get-syms-by-level keymap xkb-key layout 0 out)))
              (if (plusp n)
                  (xkb-keysym-to-lower (cffi:mem-ref (cffi:mem-ref out :pointer) :uint32))
                  0)))))))

(defun handle-vt-switch (mods sym)
  "Ctrl+Alt+F1..F12 で VT 切り替え (DRM バックエンドのみ)。"
  (when (and *session* (not (cffi:null-pointer-p *session*))
             (= (logand mods (logior +mod-ctrl+ +mod-alt+)) (logior +mod-ctrl+ +mod-alt+))
             (<= #xffbe sym #xffc9))
    (wlr-session-change-vt *session* (1+ (- sym #xffbe)))
    t))

;;; clwwm 自身の画面 (ui-modal) を出している間のキーリピート。
;;; アプリへのキーリピートはアプリ側がする (wl_keyboard の repeat_info) が、
;;; clwwm 自身の画面に渡したキーは clwwm が繰り返す。
(defvar *ui-repeat* nil "長押し中のキー: (kb keycode modal)")
(defvar *ui-repeat-timer* nil)

(defun ui-repeat-stop ()
  (setf *ui-repeat* nil)
  (when *ui-repeat-timer* (wl-event-source-timer-update *ui-repeat-timer* 0)))

(cffi:defcallback ui-repeat-tick :int ((data :pointer))
  (declare (ignore data))
  (handler-case
      (destructuring-bind (&optional kb keycode modal) *ui-repeat*
        ;; 画面が閉じた (別の画面になった)、キーボードが外れたなら、やめる
        (if (and kb (eq *ui-modal* modal) (member kb *keyboards* :test #'cffi:pointer-eq))
            (progn
              (ui-modal-handle-key kb keycode (wlr-keyboard-get-modifiers kb))
              (if (eq *ui-modal* modal)
                  (ui-repeat-arm (max 1 (floor 1000 *repeat-rate*)))
                  (setf *ui-repeat* nil)))
            (setf *ui-repeat* nil)))
    (error (e)
      (setf *ui-repeat* nil)
      (log-line "clwwm: key repeat: ~a" e)))
  0)

(defun ui-repeat-arm (ms)
  (unless *ui-repeat-timer*
    (setf *ui-repeat-timer* (wl-event-loop-add-timer (wl-display-get-event-loop *display*)
                                                     (cffi:callback ui-repeat-tick) (cffi:null-pointer))))
  (wl-event-source-timer-update *ui-repeat-timer* ms))

(defun ui-modal-key-press (kb keycode mods)
  "clwwm 自身の画面にキーを渡し、画面が開いたままなら長押しで繰り返す (修飾キーだけは除く)。T を返す。"
  (ui-repeat-stop)
  (ui-modal-handle-key kb keycode mods)
  (when (and *ui-modal* (plusp *repeat-rate*)
             (not (modifier-keysym-p (key-sym kb keycode))))
    (setf *ui-repeat* (list kb keycode *ui-modal*))
    (ui-repeat-arm *repeat-delay*))
  t)

(defun handle-modifiers (kb)
  ;; Alt+Tab で回している最中に Alt を離したら、そこで決める
  (when (and *switch* (not (logtest (wlr-keyboard-get-modifiers kb) +mod-alt+)))
    (switch-finish))
  (unless (ime-handle-modifiers kb)
    (wlr-seat-set-keyboard *seat* kb)
    (wlr-seat-keyboard-notify-modifiers
     *seat* (cffi:inc-pointer kb +off-keyboard-modifiers+))))

(defun handle-key (kb event)
  (let* ((time (cffi:mem-ref event :uint32 +off-key-event-time+))
         (keycode (cffi:mem-ref event :uint32 +off-key-event-keycode+))
         (state (cffi:mem-ref event :int +off-key-event-state+))
         (handled nil))
    (cond
      ((= state +state-pressed+)
       (let* ((mods (wlr-keyboard-get-modifiers kb))
              (sym (key-base-keysym kb (+ keycode 8))))
         ;; ロック中はキーバインドを効かせない (VT 切り替えだけは残す)
         (when (or (handle-vt-switch mods sym)
                   (and (not (locked-p))
                        ;; clwwm 自身の画面 (ウィンドウ選択など) を出している間は、キーはすべてそれが受け取る
                        (if (ui-modal-active-p)
                            (ui-modal-key-press kb keycode mods)
                            (dispatch-binding mods sym))))
           (setf handled t)
           (pushnew keycode *swallowed-keys*))))
      (t
       (when (eql keycode (second *ui-repeat*)) (ui-repeat-stop))
       (when (member keycode *swallowed-keys*)
         (setf *swallowed-keys* (remove keycode *swallowed-keys*)
               handled t))))
    ;; IME (fcitx5 など) がキーボードをグラブしていれば、キーは IME に渡す
    (unless (or handled (ime-handle-key kb time keycode state))
      (wlr-seat-set-keyboard *seat* kb)
      (wlr-seat-keyboard-notify-key *seat* time keycode state))))

(defun mod-held-p ()
  (let ((kb (wlr-seat-get-keyboard *seat*)))
    (and (not (cffi:null-pointer-p kb))
         (logtest (wlr-keyboard-get-modifiers kb) *mod*))))

;;; ---------------------------------------------------------------- ヒットテスト
(defun cursor-pos ()
  (values (cffi:mem-ref *cursor* :double +off-cursor-x+)
          (cffi:mem-ref *cursor* :double +off-cursor-y+)))

(defun desktop-at (lx ly)
  "(values win surface sx sy)。何もなければ NIL。"
  (cffi:with-foreign-objects ((nx :double) (ny :double))
    (let ((node (wlr-scene-node-at *scene* lx ly nx ny)))
      (when (and node (not (cffi:null-pointer-p node))
                 (= (cffi:mem-ref node :int 0) +scene-node-buffer+))
        (let* ((sb (wlr-scene-buffer-from-node node))
               (ss (wlr-scene-surface-try-from-buffer sb)))
          (unless (cffi:null-pointer-p ss)
            (let ((surface (cffi:mem-ref ss :pointer +off-scene-surface-surface+))
                  (win nil)
                  (p (cffi:mem-ref node :pointer +off-node-parent+)))
              (loop until (or win (cffi:null-pointer-p p))
                    do (setf win (gethash (cffi:pointer-address p) *container-table*))
                       (setf p (cffi:mem-ref p :pointer +off-node-parent+)))
              (values win surface
                      (cffi:mem-ref nx :double) (cffi:mem-ref ny :double)))))))))

(defun window-at-cursor ()
  (multiple-value-bind (cx cy) (cursor-pos)
    (values (desktop-at cx cy))))

;;; ---------------------------------------------------------------- ポインタ
(defvar *cursor-image* nil "最後に設定したカーソル名 (同じ名前を毎モーション設定しないため)")

(defun set-cursor-image (name)
  (unless (equal name *cursor-image*)
    (setf *cursor-image* name)
    (wlr-cursor-set-xcursor *cursor* *xcursor-manager* name)))

(defun seat-focused-client-p (client)
  "CLIENT が、ポインタフォーカス中のクライアントで、grab 中でもないとき T。
(カーソル画像を変えてよいかの判定)"
  (and (null *grab*)
       (cffi:pointer-eq client (cffi:mem-ref *seat* :pointer +off-seat-focused-client+))))

;; grab 構造体のスロットは reload では増やせないので、リサイズの方向は別の変数に持つ
(defvar *resize-direction* '(1 . 1)
  "リサイズ中に動かす辺 (横 . 縦)。横は -1 = 左 / 0 = 動かさない / 1 = 右、縦は -1 = 上 / 0 = 動かさない / 1 = 下。")

;; grovel の定数は reload で増やせないので、ここで宣言する (wlr_xdg_toplevel_resize_event)
(cffi:defcstruct toplevel-resize-event
  (toplevel :pointer) (seat :pointer) (serial :uint32) (edges :uint32))

(defun resize-event-direction (event)
  "client のリサイズ要求 EVENT の辺 (enum wlr_edges) を *resize-direction* の形にする。指定が無ければ NIL。"
  (let ((edges (cffi:foreign-slot-value event '(:struct toplevel-resize-event) 'edges)))
    (flet ((side (minus plus)
             (cond ((logtest edges minus) -1) ((logtest edges plus) 1) (t 0))))
      (let ((h (side 4 8)) (v (side 1 2))) ; 上 1、下 2、左 4、右 8
        (unless (= 0 h v) (cons h v))))))

(defun resize-direction-at (w cx cy)
  "カーソル位置から、W のどの辺を動かすかを決める。縦横 3 等分の 9 マスで、端のマスはその辺や角、
中央のマスは一番近い角。"
  (flet ((side (pos size)
           (cond ((< (* 3 pos) size) -1) ((>= (* 3 pos) (* 2 size)) 1) (t 0)))
         (half (pos size) (if (< (* 2 pos) size) -1 1)))
    (let* ((px (- cx (win-x w))) (py (- cy (win-y w)))
           (h (side px (win-w w))) (v (side py (win-h w))))
      (if (= 0 h v)
          (cons (half px (win-w w)) (half py (win-h w)))
          (cons h v)))))

(defun resize-cursor-name (direction)
  (destructuring-bind (h . v) direction
    (format nil "~a~a-resize" (case v (-1 "n") (1 "s") (t "")) (case h (-1 "w") (1 "e") (t "")))))

(defun resize-geometry (geo direction dx dy)
  "開始時の外形 GEO (x y w h) の DIRECTION の辺を (DX DY) 動かした (values x y w h)。反対側の辺は動かない。"
  (destructuring-bind (x y w h) geo
    (flet ((axis (pos size side delta min)
             (let ((new (if (= side 0) size (max min (round (+ size (* side delta)))))))
               (values (if (= side -1) (- (+ pos size) new) pos) new))))
      (multiple-value-bind (nx nw) (axis x w (car direction) dx 120)
        (multiple-value-bind (ny nh) (axis y h (cdr direction) dy 80)
          (values nx ny nw nh))))))

(defun begin-grab (w mode &optional direction)
  "W の移動 / リサイズを始める。DIRECTION はリサイズの方向 (*resize-direction* の形。NIL ならカーソル位置で決める)。"
  (when (and w (not (locked-p)) (win-mapped w) (visible-p w) (not (win-fullscreen w)))
    (multiple-value-bind (cx cy) (cursor-pos)
      (unless (win-floating w) (set-floating w t))
      (setf *grab* (make-grab :mode mode :win w
                              :dx (- cx (win-x w)) :dy (- cy (win-y w))
                              :start (cons cx cy)
                              :geo (list (win-x w) (win-y w) (win-w w) (win-h w)))
            *resize-direction* (or direction (resize-direction-at w cx cy)))
      (focus-window w)
      (wlr-seat-pointer-notify-clear-focus *seat*)
      (set-cursor-image (if (eq mode :move) "grabbing" (resize-cursor-name *resize-direction*)))
      (arrange))))

(defun end-grab ()
  (let ((w (and *grab* (grab-win *grab*))))
    (setf *grab* nil)
    ;; ドラッグで別のモニターへ持っていったら、そのモニターのウィンドウにする
    (when (and w (win-mapped w)) (update-win-monitor w)))
  (set-cursor-image "default"))

(defvar *drag-icon* nil "ドラッグ中のアイコンの scene tree")

(defun update-drag-icon ()
  (when *drag-icon*
    (multiple-value-bind (cx cy) (cursor-pos)
      (wlr-scene-node-set-position *drag-icon* (round cx) (round cy)))))

;;; ---- 相対ポインタ / ポインタ拘束 (ゲームなどの視点操作用)
(defvar *relative-pointer* nil "zwp_relative_pointer_manager_v1")
(defvar *constraints* nil "zwp_pointer_constraints_v1")
(defvar *constraint* nil "有効なポインタ拘束 (なければ NIL)")
(defvar *constraint-win* nil "*constraint* のウィンドウ")
(defconstant +constraint-locked+ 0)

(defun deactivate-constraint ()
  (when *constraint*
    (wlr-pointer-constraint-v1-send-deactivated *constraint*)
    (setf *constraint* nil *constraint-win* nil)))

(defun update-constraint (win surface)
  "ポインタが SURFACE の上にあるなら、その surface のポインタ拘束を有効にする。"
  (let ((c (if (and surface *constraints*)
               (wlr-pointer-constraints-v1-constraint-for-surface *constraints* surface *seat*)
               (cffi:null-pointer))))
    (cond ((cffi:null-pointer-p c) (deactivate-constraint))
          ((and *constraint* (cffi:pointer-eq c *constraint*)) nil)
          (t (deactivate-constraint)
             (setf *constraint* c *constraint-win* win)
             (wlr-pointer-constraint-v1-send-activated c)))))

(defun setup-pointer-constraints ()
  (setf *relative-pointer* (wlr-relative-pointer-manager-v1-create *display*)
        *constraints* (wlr-pointer-constraints-v1-create *display*))
  (add-listener (sig *constraints* +off-constraints-new+)
                (lambda (c)
                  (listen-until-destroy
                   (sig c +off-constraint-destroy+) '()
                   (lambda ()
                     (when (and *constraint* (cffi:pointer-eq c *constraint*))
                       (setf *constraint* nil *constraint-win* nil))))
                  ;; すでにポインタがその surface の上にあれば、すぐ有効にする
                  (multiple-value-bind (cx cy) (cursor-pos)
                    (multiple-value-bind (w surface) (desktop-at cx cy)
                      (update-constraint w surface))))))

(defun handle-pointer-motion (e)
  "相対モーションを client に送り、ポインタ拘束 (lock / confine) を守ってカーソルを動かす。"
  (let ((dx (* *pointer-speed* (cffi:mem-ref e :double +off-motion-event-dx+)))
        (dy (* *pointer-speed* (cffi:mem-ref e :double +off-motion-event-dy+)))
        (time (cffi:mem-ref e :uint32 +off-motion-event-time+)))
    (wlr-relative-pointer-manager-v1-send-relative-motion
     *relative-pointer* *seat* (* time 1000) dx dy
     (cffi:mem-ref e :double +off-motion-event-udx+)
     (cffi:mem-ref e :double +off-motion-event-udy+))
    ;; フォーカスが外れたウィンドウの拘束は解く
    (when (and *constraint* (not (eq *constraint-win* *focused*)))
      (deactivate-constraint))
    (cond
      ((and *constraint* (= (cffi:mem-ref *constraint* :int +off-constraint-type+) +constraint-locked+))
       nil)                             ; lock: カーソルは動かさない
      (t
       (when *constraint*               ; confine: ウィンドウの中に収める
         (multiple-value-bind (cx cy) (cursor-pos)
           (let ((w *constraint-win*))
             (setf dx (- (max (win-x w) (min (+ cx dx) (+ (win-x w) (win-w w) -1))) cx)
                   dy (- (max (win-y w) (min (+ cy dy) (+ (win-y w) (win-h w) -1))) cy)))))
       (wlr-cursor-move *cursor* (cffi:mem-ref e :pointer +off-motion-event-pointer+) dx dy)
       (process-cursor-motion time)))))

(defun update-pointer-focus (cx cy time)
  "カーソル (CX, CY) の下の surface へ、ポインタの enter / motion を送る (キーボードフォーカスは動かさない)。
(values w surface) を返す。"
  (multiple-value-bind (w surface sx sy) (desktop-at cx cy)
    ;; ロック中はロック surface にだけ送る (ほかの層は隠してあるので、念のため)
    (when (and surface (locked-p) (not (lock-surface-p surface)))
      (setf w nil surface nil))
    (cond
      ((null surface)
       (deactivate-constraint)
       (set-cursor-image "default")
       (wlr-seat-pointer-notify-clear-focus *seat*))
      (t
       (update-constraint w surface)
       (wlr-seat-pointer-notify-enter *seat* surface sx sy)
       (wlr-seat-pointer-notify-motion *seat* time sx sy)))
    (values w surface)))

;; ffi.lisp は reload されないので、ここで宣言する
(defwl "wlr_seat_pointer_has_grab" wlr-seat-pointer-has-grab :bool (s :pointer))
(defwl "wlr_seat_pointer_surface_has_focus" wlr-seat-pointer-surface-has-focus :bool
  (s :pointer) (surface :pointer))

(defvar *buttons-down* nil "client に押したと送って、まだ離していないボタン")

(defvar *button-grab* nil
  "implicit grab: ボタンを押したときのポインタフォーカスの (surface 原点x 原点y) (原点はレイアウト座標)。
押している間は、カーソルが外へ出てもその surface に motion を送り続ける。")

(defun send-button (time button state)
  "BUTTON の押下 / 解放を client に送り、押しているボタンを数える。"
  (if (= state +state-released+)
      (setf *buttons-down* (remove button *buttons-down*))
      (pushnew button *buttons-down*))
  (wlr-seat-pointer-notify-button *seat* time button state))

(defun begin-implicit-grab (surface sx sy cx cy)
  "最初のボタンを押した: SURFACE がポインタフォーカスなら、離すまでそこに motion を送る。"
  (when (and surface (null (rest *buttons-down*))
             (wlr-seat-pointer-surface-has-focus *seat* surface))
    (setf *button-grab* (list surface (- cx sx) (- cy sy)))))

(defun implicit-grab-motion (cx cy time)
  "implicit grab 中なら、押した surface の局所座標で motion を送って T を返す (外へ出たら負や幅超えの座標)。
leave を送ると、client はボタンを押したまま座標を失う (Xwayland 上の X client はノブが跳ぶ)。
drag (data device) などの seat の grab 中は wlroots の grab に任せる。surface が消えたら grab も終わり。"
  (when *button-grab*
    (destructuring-bind (surface ox oy) *button-grab*
      (cond ((not (and *buttons-down* (wlr-seat-pointer-surface-has-focus *seat* surface)))
             (setf *button-grab* nil))
            ((not (wlr-seat-pointer-has-grab *seat*))
             (wlr-seat-pointer-notify-motion *seat* time (- cx ox) (- cy oy))
             t)))))

(defun process-cursor-motion (time)
  (update-drag-icon)
  (cursor-moved)
  (multiple-value-bind (cx cy) (cursor-pos)
    (when (locked-p)
      ;; ロック中: カーソルのあるモニターのロック surface にキーボードも渡す
      (let ((m (monitor-at cx cy)))
        (when (and m (not (eq m *selmon*)))
          (setf *selmon* m)
          (sync-keyboard-focus)))
      (update-pointer-focus cx cy time)
      (return-from process-cursor-motion))
    (case (and *grab* (grab-mode *grab*))
      (:move
       (let ((w (grab-win *grab*)))
         (when (win-mapped w)
           (set-geometry w (round (- cx (grab-dx *grab*))) (round (- cy (grab-dy *grab*)))
                         (win-w w) (win-h w)))))
      (:resize
       (let ((w (grab-win *grab*)))
         (when (win-mapped w)
           (multiple-value-bind (x y width height)
               (resize-geometry (grab-geo *grab*) *resize-direction*
                                (- cx (car (grab-start *grab*))) (- cy (cdr (grab-start *grab*))))
             (set-geometry w x y width height)))))
      (t
       (when (implicit-grab-motion cx cy time)
         (return-from process-cursor-motion))
       ;; カーソルのあるモニターが選択中のモニターになる
       (let ((m (monitor-at cx cy)))
         (when (and m (not (eq m *selmon*)))
           (setf *selmon* m)
           (when *focus-follows-mouse* (refocus))))
       (multiple-value-bind (w surface) (update-pointer-focus cx cy time)
         (when *focus-follows-mouse* (focus-under-pointer w surface cx cy)))))))

(defun handle-cursor-button (event)
  (let ((time (cffi:mem-ref event :uint32 +off-button-event-time+))
        (button (cffi:mem-ref event :uint32 +off-button-event-button+))
        (state (cffi:mem-ref event :int +off-button-event-state+)))
    (cond
      ((= state +state-released+)
       (cond (*grab* (end-grab))
             (t
              (send-button time button state)
              ;; 全部離した: 押していた間に動いた先の surface へフォーカスを移す
              (when (and *button-grab* (null *buttons-down*))
                (setf *button-grab* nil)
                (process-cursor-motion time)))))
      ((locked-p)
       (send-button time button state))
      ((ui-modal-active-p)
       (multiple-value-bind (cx cy) (cursor-pos)
         (ui-modal-handle-button cx cy)))
      (t
       (multiple-value-bind (cx cy) (cursor-pos)
        (multiple-value-bind (w surface sx sy) (desktop-at cx cy)
         (if (and w (mod-held-p) (or (= button +btn-left+) (= button +btn-right+)))
             (begin-grab w (if (= button +btn-left+) :move :resize))
             (progn
               (send-button time button state)
               (begin-implicit-grab surface sx sy cx cy)
               (focus-under-pointer w surface cx cy :click t)))))))))

(defun handle-cursor-axis (event)
  (wlr-seat-pointer-notify-axis
   *seat*
   (cffi:mem-ref event :uint32 +off-axis-event-time+)
   (cffi:mem-ref event :int +off-axis-event-orientation+)
   (cffi:mem-ref event :double +off-axis-event-delta+)
   (cffi:mem-ref event :int32 +off-axis-event-delta-discrete+)
   (cffi:mem-ref event :int +off-axis-event-source+)
   (cffi:mem-ref event :int +off-axis-event-relative-direction+)))

(defvar *cursor-theme* nil
  "カーソルテーマ名 (例: \"Bibata-Modern-Ice\")。NIL なら環境変数 XCURSOR_THEME に従う。
init.lisp で (setf *cursor-theme* \"...\")。実行中は (set-cursor-theme ...) で変える。子プロセスにも環境変数で引き継ぐ。")
(defvar *cursor-size* nil
  "カーソルのサイズ (px)。NIL なら環境変数 XCURSOR_SIZE、それも無ければ 24。実行中は (set-cursor-theme ...) で変える。")

;; ffi.lisp は reload の対象外なので、実行中に反映できるようここで宣言する
(defwl "wlr_xcursor_manager_destroy" wlr-xcursor-manager-destroy :void (m :pointer))

(defun make-xcursor-manager ()
  "*cursor-theme* と *cursor-size* (無ければ環境変数、既定 24) で xcursor manager を作る。
子プロセスにも同じテーマを渡すため XCURSOR_THEME / XCURSOR_SIZE も更新する。"
  (let ((size (or *cursor-size*
                  (ignore-errors (parse-integer (or (sb-ext:posix-getenv "XCURSOR_SIZE") "")))
                  24))
        (theme (or *cursor-theme* (sb-ext:posix-getenv "XCURSOR_THEME"))))
    (setenv "XCURSOR_SIZE" (princ-to-string size))
    (when theme (setenv "XCURSOR_THEME" theme))
    (if theme
        (cffi:with-foreign-string (s theme)
          (wlr-xcursor-manager-create s size))
        (wlr-xcursor-manager-create (cffi:null-pointer) size))))

(defun set-cursor-theme (&optional (theme *cursor-theme*) (size *cursor-size*))
  "実行中にカーソルのテーマとサイズを変える (例: (set-cursor-theme \"Bibata-Modern-Ice\" 32))。
起動済みのアプリには反映されない (新しく起動するものから)。"
  (setf *cursor-theme* theme *cursor-size* size)
  (let ((old *xcursor-manager*))
    (setf *xcursor-manager* (make-xcursor-manager))
    (setf *cursor-image* nil)
    (set-cursor-image "default")
    (when old (wlr-xcursor-manager-destroy old)))
  (list theme size))

(defun setup-cursor ()
  (setf *cursor* (wlr-cursor-create))
  (wlr-cursor-attach-output-layout *cursor* *output-layout*)
  (setf *xcursor-manager* (make-xcursor-manager))
  (add-listener (sig *cursor* +off-cursor-motion+)
                (lambda (e) (handle-pointer-motion e)))
  (add-listener (sig *cursor* +off-cursor-motion-absolute+)
                (lambda (e)
                  (wlr-cursor-warp-absolute *cursor* (cffi:mem-ref e :pointer +off-abs-event-pointer+)
                                            (cffi:mem-ref e :double +off-abs-event-x+)
                                            (cffi:mem-ref e :double +off-abs-event-y+))
                  (process-cursor-motion (cffi:mem-ref e :uint32 +off-abs-event-time+))))
  (add-listener (sig *cursor* +off-cursor-button+) 'handle-cursor-button)
  (add-listener (sig *cursor* +off-cursor-axis+) 'handle-cursor-axis)
  (add-listener (sig *cursor* +off-cursor-frame+)
                (lambda (e) (declare (ignore e)) (wlr-seat-pointer-notify-frame *seat*)))
  ;; クライアントからのカーソル画像・クリップボード要求
  (add-listener (sig *seat* +off-seat-request-set-cursor+)
                (lambda (e)
                  (when (seat-focused-client-p (cffi:mem-ref e :pointer +off-set-cursor-event-client+))
                    (setf *cursor-image* nil) ; クライアントの画像に置き換わる
                    (wlr-cursor-set-surface
                     *cursor* (cffi:mem-ref e :pointer +off-set-cursor-event-surface+)
                     (cffi:mem-ref e :int32 +off-set-cursor-event-hotspot-x+)
                     (cffi:mem-ref e :int32 +off-set-cursor-event-hotspot-y+)))))
  (add-listener (sig *seat* +off-seat-request-set-selection+)
                (lambda (e)
                  (wlr-seat-set-selection
                   *seat* (cffi:mem-ref e :pointer +off-set-selection-event-source+)
                   (cffi:mem-ref e :uint32 +off-set-selection-event-serial+))))
  (add-listener (sig *seat* +off-seat-request-set-primary-selection+)
                (lambda (e)
                  (wlr-seat-set-primary-selection
                   *seat* (cffi:mem-ref e :pointer +off-set-primary-event-source+)
                   (cffi:mem-ref e :uint32 +off-set-primary-event-serial+))))
  ;; ドラッグ&ドロップ
  (add-listener (sig *seat* +off-seat-request-start-drag+)
                (lambda (e)
                  (let ((drag (cffi:mem-ref e :pointer +off-start-drag-event-drag+))
                        (serial (cffi:mem-ref e :uint32 +off-start-drag-event-serial+)))
                    (if (wlr-seat-validate-pointer-grab-serial
                         *seat* (cffi:mem-ref e :pointer +off-start-drag-event-origin+) serial)
                        (wlr-seat-start-pointer-drag *seat* drag serial)
                        (let ((source (cffi:mem-ref drag :pointer +off-drag-source+)))
                          (unless (cffi:null-pointer-p source)
                            (wlr-data-source-destroy source)))))))
  (add-listener (sig *seat* +off-seat-start-drag+)
                (lambda (drag)
                  (let ((icon (cffi:mem-ref drag :pointer +off-drag-icon+)))
                    (unless (cffi:null-pointer-p icon)
                      (let ((tree (wlr-scene-drag-icon-create (aref *layer-trees* +tree-overlay+) icon)))
                        (setf *drag-icon* tree)
                        (update-drag-icon)
                        (listen-until-destroy (sig icon +off-drag-icon-destroy+) '()
                                              (lambda () (setf *drag-icon* nil))))))))
  ;; wp_cursor_shape_v1 (GTK4 / Qt6 などが使う)
  (add-listener (sig (wlr-cursor-shape-manager-v1-create *display* +cursor-shape-version+) +off-cursor-shape-manager-request+)
                (lambda (e)
                  (when (seat-focused-client-p (cffi:mem-ref e :pointer +off-cursor-shape-event-client+))
                    (set-cursor-image
                     (wlr-cursor-shape-v1-name (cffi:mem-ref e :int +off-cursor-shape-event-shape+))))))
  (set-cursor-image "default"))
