;;;; 日本語入力 (fcitx5 など): text-input-v3 (アプリ側) と input-method-v2 (IME 側) の中継
;;;;
;;;; 流れ:
;;;;   アプリ --text-input-v3--> コンポジタ --input-method-v2--> IME (fcitx5)
;;;;   - フォーカスが移るたびに、同じクライアントの text-input へ enter / leave を送る
;;;;   - text-input が有効 (enable) になったら IME を activate し、周辺テキスト等を渡す
;;;;   - IME のキーボードグラブがある間、キー入力は seat ではなく IME に渡す
;;;;   - IME の確定文字列 / 未確定文字列を、有効な text-input へ返す
;;;;   - IME の候補窓 (input-popup-surface) を、カーソル矩形の近くに overlay で置く
(in-package #:clwwm)

(defvar *text-inputs* '() "wlr_text_input_v3* のリスト")
(defvar *input-method* nil "wlr_input_method_v2* (同時に 1 つだけ受け付ける)")
(defvar *im-grab* nil "IME のキーボードグラブ (wlr_input_method_keyboard_grab_v2*)")
(defvar *im-grab-keyboard* nil "グラブに最後に設定した wlr_keyboard* (キーごとに keymap を送り直さないため)")
(defvar *im-popups* '() "候補窓: (wlr_input_popup_surface_v2* . scene tree) のリスト")
(defvar *kb-focus-surface* nil "キーボードフォーカス中の wlr_surface* (なければ NIL)")
(defvar *virtual-keyboard-clients* (make-hash-table :test 'eql)
  "仮想キーボードのアドレス -> それを作った wl_client (IME 自身の仮想キーボードを見分けるため)")

;;; ---------------------------------------------------------------- 補助

(defun same-client-p (resource-a resource-b)
  (cffi:pointer-eq (wl-resource-get-client  resource-a) (wl-resource-get-client  resource-b)))

(defun ti-focused-surface (ti) (cffi:mem-ref ti :pointer +off-ti-focused-surface+))
(defun ti-enabled-p (ti) (cffi:mem-ref ti :bool +off-ti-current-enabled+))

(defun active-text-input ()
  "フォーカス中のクライアントで有効になっている text-input (なければ NIL)。"
  (find-if (lambda (ti) (and (ti-enabled-p ti) (not (cffi:null-pointer-p (ti-focused-surface ti)))))
           *text-inputs*))

(defun c-string-or-empty (p)
  (if (cffi:null-pointer-p p) "" (cffi:foreign-string-to-lisp p)))

;;; ---------------------------------------------------------------- アプリ → IME
(defun send-im-state (ti)
  "TI の現在の状態 (周辺テキスト・変更の原因・内容の種類) を IME へ送る。"
  (let ((im *input-method*))
    (wlr-input-method-v2-send-surrounding-text
     im (c-string-or-empty (cffi:mem-ref ti :pointer +off-ti-surr-text+))
     (cffi:mem-ref ti :uint32 +off-ti-surr-cursor+) (cffi:mem-ref ti :uint32 +off-ti-surr-anchor+))
    (wlr-input-method-v2-send-text-change-cause im (cffi:mem-ref ti :uint32 +off-ti-cause+))
    (wlr-input-method-v2-send-content-type
     im (cffi:mem-ref ti :uint32 +off-ti-hint+) (cffi:mem-ref ti :uint32 +off-ti-purpose+))
    (wlr-input-method-v2-send-done im)))

(defun activate-input-method (ti)
  (when *input-method*
    (wlr-input-method-v2-send-activate *input-method*)
    (send-im-state ti)))

(defun deactivate-input-method ()
  (when *input-method*
    (wlr-input-method-v2-send-deactivate *input-method*)
    (wlr-input-method-v2-send-done *input-method*)))

(defun text-input-enabled (ti)
  (unless (cffi:null-pointer-p (ti-focused-surface ti))
    (activate-input-method ti)
    (update-im-popups)))

(defun text-input-committed (ti)
  (when (and *input-method* (eq ti (active-text-input)))
    (send-im-state ti)
    (update-im-popups)))

(defun text-input-disabled (ti)
  (unless (cffi:null-pointer-p (ti-focused-surface ti))
    (deactivate-input-method)
    (update-im-popups)))

(defun handle-new-text-input (ti)
  (push ti *text-inputs*)
  (listen-until-destroy
   (sig ti +off-ti-destroy+)
   (list (cons (sig ti +off-ti-enable+) (fn0 (text-input-enabled ti)))
         (cons (sig ti +off-ti-commit+) (fn0 (text-input-committed ti)))
         (cons (sig ti +off-ti-disable+) (fn0 (text-input-disabled ti))))
   (lambda ()
     (when (eq ti (active-text-input)) (deactivate-input-method))
     (setf *text-inputs* (remove ti *text-inputs*))
     (update-im-popups)))
  ;; すでにフォーカス中のクライアントなら、すぐ enter を送る
  (when (and *kb-focus-surface*
             (same-client-p (cffi:mem-ref ti :pointer +off-ti-resource+)
                            (cffi:mem-ref *kb-focus-surface* :pointer +off-surface-resource+)))
    (wlr-text-input-v3-send-enter ti *kb-focus-surface*)))

(defun ime-focus-changed (surface)
  "キーボードフォーカスが SURFACE (NULL ポインタ可) に移ったとき、text-input の enter / leave を送る。"
  (let ((surface (and surface (not (cffi:null-pointer-p surface)) surface)))
    (setf *kb-focus-surface* surface)
    (dolist (ti *text-inputs*)
      (let ((focused (ti-focused-surface ti)))
        (cond ((and surface
                    (same-client-p (cffi:mem-ref ti :pointer +off-ti-resource+)
                                   (cffi:mem-ref surface :pointer +off-surface-resource+)))
               (unless (cffi:pointer-eq focused surface)
                 (unless (cffi:null-pointer-p focused) (wlr-text-input-v3-send-leave ti))
                 (wlr-text-input-v3-send-enter ti surface)))
              ((not (cffi:null-pointer-p focused))
               (when (eq ti (active-text-input)) (deactivate-input-method))
               (wlr-text-input-v3-send-leave ti)))))
    (update-im-popups)))

;;; ---------------------------------------------------------------- IME → アプリ
(defun relay-im-commit ()
  "IME の commit (削除・確定文字列・未確定文字列) を、有効な text-input へ返す。"
  (let ((ti (active-text-input)) (im *input-method*))
    (when ti
      (let ((before (cffi:mem-ref im :uint32 +off-im-delete-before+))
            (after (cffi:mem-ref im :uint32 +off-im-delete-after+))
            (commit (cffi:mem-ref im :pointer +off-im-commit-text+))
            (preedit (cffi:mem-ref im :pointer +off-im-preedit-text+)))
        (when (or (plusp before) (plusp after))
          (wlr-text-input-v3-send-delete-surrounding-text ti before after))
        (unless (cffi:null-pointer-p commit)
          (wlr-text-input-v3-send-commit-string ti commit))
        (unless (cffi:null-pointer-p preedit)
          (wlr-text-input-v3-send-preedit-string
           ti preedit (cffi:mem-ref im :int32 +off-im-preedit-begin+)
           (cffi:mem-ref im :int32 +off-im-preedit-end+)))
        (wlr-text-input-v3-send-done ti)))))

;;; ---------------------------------------------------------------- キーボードグラブ
(defun ime-own-keyboard-p (kb)
  "KB が IME 自身の仮想キーボード (IME が確定キーを注入するもの) か。グラブに戻すとループする。"
  (let ((client (gethash (cffi:pointer-address kb) *virtual-keyboard-clients*)))
    (and client *input-method*
         (cffi:pointer-eq client (wl-resource-get-client  (cffi:mem-ref *input-method* :pointer +off-im-resource+))))))

(defun grab-keyboard-for (kb)
  "グラブが KB を見ているようにして、グラブを返す (グラブが無い / KB が IME 自身のものなら NIL)。"
  (when (and *im-grab* (not (ime-own-keyboard-p kb)))
    (unless (and *im-grab-keyboard* (cffi:pointer-eq kb *im-grab-keyboard*))
      (wlr-input-method-keyboard-grab-v2-set-keyboard *im-grab* kb)
      (setf *im-grab-keyboard* kb))
    *im-grab*))

(defun ime-handle-key (kb time keycode state)
  "IME がグラブ中なら、キーを IME へ渡して T を返す。"
  (let ((grab (grab-keyboard-for kb)))
    (when grab
      (wlr-input-method-keyboard-grab-v2-send-key grab time keycode state)
      t)))

(defun ime-handle-modifiers (kb)
  (let ((grab (grab-keyboard-for kb)))
    (when grab
      (wlr-input-method-keyboard-grab-v2-send-modifiers
       grab (cffi:inc-pointer kb +off-keyboard-modifiers+))
      t)))

(defun ime-keyboard-added (kb client)
  "仮想キーボードを作ったクライアントを覚える。"
  (when client (setf (gethash (cffi:pointer-address kb) *virtual-keyboard-clients*) client)))

(defun virtual-keyboard-p (kb)
  "KB がクライアントの作った仮想キーボード (zwp_virtual_keyboard_v1) か。"
  (nth-value 1 (gethash (cffi:pointer-address kb) *virtual-keyboard-clients*)))

(defun ime-keyboard-removed (kb)
  (remhash (cffi:pointer-address kb) *virtual-keyboard-clients*)
  (when (and *im-grab-keyboard* (cffi:pointer-eq kb *im-grab-keyboard*))
    (setf *im-grab-keyboard* nil)))

(defun handle-im-grab (grab)
  (setf *im-grab* grab *im-grab-keyboard* nil)
  ;; keymap を IME に渡すため、いま seat が使っているキーボードを設定する
  (let ((kb (wlr-seat-get-keyboard *seat*)))
    (unless (cffi:null-pointer-p kb)
      (wlr-input-method-keyboard-grab-v2-set-keyboard grab kb)
      (setf *im-grab-keyboard* kb)))
  (listen-until-destroy (sig grab +off-imgrab-destroy+) '()
                        (lambda ()
                          (when (and *im-grab* (cffi:pointer-eq *im-grab* grab))
                            (setf *im-grab* nil *im-grab-keyboard* nil)))))

;;; ---------------------------------------------------------------- 候補窓
(defun focus-surface-origin ()
  "キーボードフォーカス中の surface の原点の layout 座標 (values x y)。なければ NIL。
ウィンドウのツリーの原点は xdg_surface の geometry の左上なので、surface の原点はそこから
geometry の x, y (CSD の影などの余白) だけ左上にある。"
  (cond (*layer-focus* (node-coords (ls-tree *layer-focus*)))
        ((focused-or-nil)
         (let ((geometry (cffi:inc-pointer (win-base *focused*) +off-xdg-surface-geometry+)))
           (multiple-value-bind (x y) (node-coords (win-tree *focused*))
             (values (- x (cffi:mem-aref geometry :int 0))
                     (- y (cffi:mem-aref geometry :int 1))))))))

(defun position-im-popup (entry)
  "候補窓を、有効な text-input のカーソル矩形の下 (入りきらなければ上) に置く。"
  (destructuring-bind (popup . tree) entry
    (let ((ti (active-text-input)))
      (wlr-scene-node-set-enabled tree (and ti t))
      (when ti
        (multiple-value-bind (ox oy) (focus-surface-origin)
          (when ox
            (let* ((rect (cffi:inc-pointer ti +off-ti-cursor-rect+))
                   (rx (+ ox (cffi:mem-aref rect :int 0)))
                   (ry (+ oy (cffi:mem-aref rect :int 1)))
                   (rw (cffi:mem-aref rect :int 2))
                   (rh (cffi:mem-aref rect :int 3))
                   (surface (cffi:mem-ref popup :pointer +off-ipopup-surface+))
                   (pw (cffi:mem-ref surface :int +off-surface-current-width+))
                   (ph (cffi:mem-ref surface :int +off-surface-current-height+))
                   (x rx) (y (+ ry rh)))
              (multiple-value-bind (bx by bw bh) (mon-box (monitor-at rx ry))
                (when (> (+ y ph) (+ by bh)) (setf y (- ry ph)))
                (setf x (max bx (min x (- (+ bx bw) pw)))))
              (wlr-scene-node-set-position tree x y)
              ;; IME には、候補窓から見たカーソル矩形の位置を教える
              (with-box (b)
                (set-box b (- rx x) (- ry y) rw rh)
                (wlr-input-popup-surface-v2-send-text-input-rectangle popup b)))))))))

(defun update-im-popups ()
  (mapc #'position-im-popup *im-popups*))

(defun handle-new-im-popup (popup)
  (let* ((surface (cffi:mem-ref popup :pointer +off-ipopup-surface+))
         (tree (wlr-scene-subsurface-tree-create (aref *layer-trees* +tree-overlay+) surface))
         (entry (cons popup tree)))
    (push entry *im-popups*)
    (listen-until-destroy
     (sig popup +off-ipopup-destroy+)
     (list (cons (sig surface +off-surface-commit+) (fn0 (position-im-popup entry))))
     (lambda () (setf *im-popups* (remove entry *im-popups*))))
    (position-im-popup entry)))

;;; ---------------------------------------------------------------- IME の接続
(defun handle-new-input-method (im)
  (if *input-method*
      (wlr-input-method-v2-send-unavailable im) ; IME は同時に 1 つだけ
      (progn
        (setf *input-method* im)
        (listen-until-destroy
         (sig im +off-im-destroy+)
         (list (cons (sig im +off-im-commit+) (fn0 (relay-im-commit)))
               (cons (sig im +off-im-new-popup+) 'handle-new-im-popup)
               (cons (sig im +off-im-grab-keyboard+) 'handle-im-grab))
         (lambda ()
           (setf *input-method* nil *im-grab* nil *im-grab-keyboard* nil)
           (update-im-popups)))
        ;; すでに入力中のフィールドがあれば IME に知らせる
        (let ((ti (active-text-input)))
          (when ti (activate-input-method ti))))))

(defun setup-ime ()
  (add-listener (sig (wlr-text-input-manager-v3-create *display*) +off-tim-text-input+)
                'handle-new-text-input)
  (add-listener (sig (wlr-input-method-manager-v2-create *display*) +off-imm-input-method+)
                'handle-new-input-method))
