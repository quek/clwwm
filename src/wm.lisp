;;;; ウィンドウ管理の中核: 状態、タイル配置、フォーカス、ワークスペース、キーバインド
;;;;
;;;; 状態はすべて特殊変数。REPL (Swank) から直接観察・変更できる。
(in-package #:clwwm)

;;; ---------------------------------------------------------------- 設定値
(defvar *terminal* "ghostty --gtk-single-instance=false")
(defvar *terminal-app-id* "com.mitchellh.ghostty" "*terminal* のウィンドウの app-id (Mod+r で、あればフォーカスする)")
(defvar *browser* "vivaldi")
(defvar *browser-app-id* "vivaldi-stable" "Mod+w で、あればフォーカスする")
(defvar *editor* "emacs")
(defvar *editor-app-id* "emacs" "Mod+e で、あればフォーカスする")
(defvar *launcher* "noctalia msg panel-toggle launcher")
(defvar *gap* 8)
(defvar *border* 2)
(defvar *mfact* 0.55)
(defvar *nmaster* 1)
(defvar *layout* :tile "現在のレイアウト: :tile / :monocle / :float")
(defvar *focus-follows-mouse* t)
(defvar *background-color* '(0.12 0.14 0.20 1.0))
(defvar *border-color-focused* '(0.36 0.56 0.96 1.0))
(defvar *border-color-unfocused* '(0.25 0.27 0.33 1.0))
(defvar *workspace-count* 9)

;;; ---------------------------------------------------------------- サーバ状態
(defvar *display* nil)
(defvar *backend* nil)
(defvar *session* nil "wlr_session* (DRM バックエンドのときだけ非 NULL)")
(defvar *renderer* nil)
(defvar *allocator* nil)
(defvar *scene* nil)
(defvar *scene-layout* nil)
(defvar *output-layout* nil)
(defvar *windows-tree* nil)
(defvar *seat* nil)
(defvar *layer-trees* (make-array 4 :initial-element nil)
  "層ごとの scene tree (添字は +tree-*+。ウィンドウは bottom と top の間)")
(defconstant +tree-background+ 0)
(defconstant +tree-bottom+ 1)
(defconstant +tree-top+ 2)
(defconstant +tree-overlay+ 3)

(defstruct (win (:conc-name win-))
  toplevel base surface container tree borders
  (x 0) (y 0) (w 0) (h 0)
  (ws 1) mon floating fullscreen mapped
  sent-w sent-h
  last-geometry saved-geo)

(defvar *windows* '() "map 済みウィンドウ (先頭がマスター)。全ワークスペースを含む。")
(defstruct grab
  "移動/リサイズ中のポインタ grab。mode は :move / :resize、dx/dy はカーソルとウィンドウ原点の差、geo は開始時の (x y w h)、start は開始時のカーソル位置 (x . y)。"
  mode win (dx 0) (dy 0) geo start)
(defvar *grab* nil "現在の grab (NIL = パススルー)")
(defvar *mru* '() "フォーカス履歴 (新しい順)")
(defvar *focused* nil)
(defvar *container-table* (make-hash-table :test 'eql) "container tree のアドレス -> win")

(defmacro with-box ((var) &body body)
  `(cffi:with-foreign-object (,var :int 4)
     ,@body))

(defun set-box (b x y w h)
  (setf (cffi:mem-aref b :int 0) x (cffi:mem-aref b :int 1) y
        (cffi:mem-aref b :int 2) w (cffi:mem-aref b :int 3) h))

(defun box-values (b)
  (values (cffi:mem-aref b :int 0) (cffi:mem-aref b :int 1)
          (cffi:mem-aref b :int 2) (cffi:mem-aref b :int 3)))

(defstruct (mon (:conc-name mon-))
  "モニター (出力ごとに 1 つ)。ワークスペースはモニターごとに独立。
OUTPUT は抜かれている間 NIL。構造体は名前で残るので、再接続 / VT 復帰で状態が戻る。
USABLE は layer-shell の exclusive zone を引いた (x y w h) (NIL なら出力全体)。
ACTIVE は画面に使っている (レイアウトに入っている) とき T。接続されていても Mod+P で切ると NIL。"
  name output (ws 1) usable
  active scene-output frame-listener)
(defvar *monitor-table* (make-hash-table :test 'equal) "出力名 -> mon (抜けても残る)")
(defvar *monitors* '() "使っているモニター (接続順。先頭がプライマリ)")
(defvar *all-monitors* '() "接続されている全モニター (使っていないものも含む、接続順)")
(defvar *selmon* nil "選択中のモニター: 新しいウィンドウが開き、ワークスペース操作が効く")
(defstruct (lsurf (:conc-name ls-))
  "layer-shell の surface。surface = wlr_layer_surface_v1*, scene = その scene 要素。"
  surface scene layer)
(defun ls-output (ls) (cffi:mem-ref (ls-surface ls) :pointer +off-lsurf-output+))
(defun ls-tree (ls) (cffi:mem-ref (ls-scene ls) :pointer +off-scene-lsurf-tree+))
(defvar *layer-focus* nil "キーボードフォーカスを占有している layer surface (あれば)")

(defun node-coords (node)
  "scene node の layout 座標 (values x y)。"
  (cffi:with-foreign-objects ((x :int) (y :int))
    (wlr-scene-node-coords node x y)
    (values (cffi:mem-ref x :int) (cffi:mem-ref y :int))))

(defun output-box (output)
  "OUTPUT のレイアウト座標系での (values x y w h)。"
  (with-box (b)
    (wlr-output-layout-get-box *output-layout* output b)
    (box-values b)))

(defun mon-box (m)
  "モニター M の (values x y w h) (出力全体)。出力が無ければ全て 0。"
  (if (and m (mon-output m))
      (output-box (mon-output m))
      (values 0 0 0 0)))

(defun usable-area (&optional (m *selmon*))
  "(values x y w h): モニター M でウィンドウを配置できる領域 (bar 等を除いたもの)。"
  (if (and m (mon-usable m))
      (values-list (mon-usable m))
      (mon-box m)))

(defun monitor-at (x y)
  "レイアウト座標 (X, Y) を含むモニター。なければ選択中のモニター。"
  (or (find-if (lambda (m)
                 (multiple-value-bind (bx by bw bh) (mon-box m)
                   (and (<= bx x) (< x (+ bx bw)) (<= by y) (< y (+ by bh)))))
               *monitors*)
      *selmon*))

(defun win-monitor (w)
  "W が属するモニター。そのモニターが抜けている間は先頭のモニターに載る。"
  (or (find (win-mon w) *monitors* :key #'mon-name :test #'equal)
      (first *monitors*)))

(defun current-ws () (if *selmon* (mon-ws *selmon*) 1))

(defun win-title (w)
  (let ((p (cffi:mem-ref (win-toplevel w) :pointer +off-toplevel-title+)))
    (unless (cffi:null-pointer-p p) (cffi:foreign-string-to-lisp p))))

(defun win-app-id (w)
  (let ((p (cffi:mem-ref (win-toplevel w) :pointer +off-toplevel-app-id+)))
    (unless (cffi:null-pointer-p p) (cffi:foreign-string-to-lisp p))))

(defmethod print-object ((w win) s)
  (print-unreadable-object (w s :type t)
    (format s "~a ~a/ws~a ~dx~d+~d+~d~:[~; float~]~:[~; full~]"
            (or (win-app-id w) (win-title w) "?") (win-mon w) (win-ws w)
            (win-w w) (win-h w) (win-x w) (win-y w) (win-floating w) (win-fullscreen w))))

(defun visible-p (w)
  (and (win-mapped w)
       (let ((m (win-monitor w))) (and m (= (win-ws w) (mon-ws m))))))
(defun visible-windows (&optional (m *selmon*))
  "モニター M に見えているウィンドウ。"
  (remove-if-not (lambda (w) (and (visible-p w) (eq (win-monitor w) m))) *windows*))

;;; ---------------------------------------------------------------- 描画ヘルパ
(defun color-array (color fn)
  (cffi:with-foreign-object (c :float 4)
    (loop for i from 0 for v in color
          do (setf (cffi:mem-aref c :float i) (float v 1.0f0)))
    (funcall fn c)))

(defun update-borders (w)
  (let ((color (if (eq w *focused*) *border-color-focused* *border-color-unfocused*)))
    (color-array color
                 (lambda (c)
                   (dolist (r (win-borders w)) (wlr-scene-rect-set-color r c))))))

(defun set-geometry (w x y width height)
  "W の外形 (枠を含む) を設定する。"
  (let* ((bw (if (win-fullscreen w) 0 *border*))
         (cw (max 1 (- width (* 2 bw))))
         (ch (max 1 (- height (* 2 bw))))
         (key (list x y width height bw)))
    (when (equal key (win-last-geometry w))
      (return-from set-geometry))
    (setf (win-last-geometry w) key)
    (setf (win-x w) x (win-y w) y (win-w w) width (win-h w) height)
    (wlr-scene-node-set-position (win-container w) x y)
    (wlr-scene-node-set-position (win-tree w) bw bw)
    (destructuring-bind (top bottom left right) (win-borders w)
      (wlr-scene-rect-set-size top width bw)
      (wlr-scene-rect-set-size bottom width bw)
      (wlr-scene-rect-set-size left bw (max 0 (- height (* 2 bw))))
      (wlr-scene-rect-set-size right bw (max 0 (- height (* 2 bw))))
      (wlr-scene-node-set-position bottom 0 (- height bw))
      (wlr-scene-node-set-position left 0 bw)
      (wlr-scene-node-set-position right (- width bw) bw)
      (dolist (r (list top bottom left right))
        (wlr-scene-node-set-enabled r (plusp bw))))
    (unless (and (eql (win-sent-w w) cw) (eql (win-sent-h w) ch))
      (setf (win-sent-w w) cw (win-sent-h w) ch)
      (wlr-xdg-toplevel-set-size (win-toplevel w) cw ch))))

;;; ---------------------------------------------------------------- レイアウト
(defun tile-rects (n x y w h)
  "マスター/スタック配置。N 個分の (x y w h) のリストを返す。"
  (let* ((nm (min *nmaster* n))
         (ns (- n nm))
         (mw (if (zerop ns) w (floor (* w *mfact*))))
         (rects '()))
    (dotimes (i nm)
      (let ((ch (floor h nm)))
        (push (list x (+ y (* i ch)) mw (if (= i (1- nm)) (- h (* i ch)) ch)) rects)))
    (dotimes (i ns)
      (let ((ch (floor h ns)))
        (push (list (+ x mw) (+ y (* i ch)) (- w mw) (if (= i (1- ns)) (- h (* i ch)) ch)) rects)))
    (nreverse rects)))

(defun inset (rect d)
  (destructuring-bind (x y w h) rect
    (list (+ x d) (+ y d) (max 1 (- w (* 2 d))) (max 1 (- h (* 2 d))))))

(defun arrange-monitor (m)
  "モニター M に見えているウィンドウを配置し直す。"
  (multiple-value-bind (ax ay aw ah) (usable-area m)
    (when (and (plusp aw) (plusp ah))
      (let* ((vis (visible-windows m))
             (tiled (remove-if (lambda (w) (or (win-floating w) (win-fullscreen w))) vis))
             (half (floor *gap* 2))
             (area (inset (list ax ay aw ah) half)))
        (multiple-value-bind (fx fy fw fh) (mon-box m)
          (dolist (w vis)
            (when (win-fullscreen w) (set-geometry w fx fy fw fh))))
        (case *layout*
          (:monocle
           (dolist (w tiled)
             (apply #'set-geometry w (inset (list ax ay aw ah) *gap*))))
          (:float nil)
          (t
           (when tiled
             (loop for w in tiled
                   for r in (tile-rects (length tiled) (first area) (second area)
                                        (third area) (fourth area))
                   do (apply #'set-geometry w (inset r half))))))
        (dolist (w vis)
          (when (and (win-floating w) (not (win-fullscreen w)))
            (set-geometry w (win-x w) (win-y w) (win-w w) (win-h w))))))))

(defun arrange ()
  "全モニターのウィンドウを配置し直す。"
  (dolist (w *windows*)
    (wlr-scene-node-set-enabled (win-container w) (visible-p w)))
  (mapc #'arrange-monitor *monitors*)
  (update-layer-visibility))

;;; ---------------------------------------------------------------- フォーカス
(defun focus-window (w &key (raise t))
  "W にキーボードフォーカスを与える (NIL ならフォーカス解除)。RAISE が NIL なら前面に出さない
(マウスの下に移っただけのフォーカスで、重なったウィンドウが入れ替わらないように)。"
  (let ((old *focused*))
    (unless (eq old w)
      (setf *focused* w)
      (when old
        (wlr-xdg-toplevel-set-activated (win-toplevel old) nil)
        (update-borders old)))
    (when w
      (setf *selmon* (or (win-monitor w) *selmon*)
            *mru* (cons w (remove w *mru*)))
      (when raise (wlr-scene-node-raise-to-top (win-container w)))
      (wlr-xdg-toplevel-set-activated (win-toplevel w) t)
      (update-borders w))
    (sync-keyboard-focus)))

(defun keyboard-enter (surface)
  "SURFACE にキーボードフォーカスを送る。"
  ;; seat のキーボードは、デバイスが消える (仮想キーボードの破棄など) と NULL になる。
  ;; その場合も enter は送る (keycodes / modifiers なしで)。
  (let ((kb (wlr-seat-get-keyboard *seat*)))
    (if (cffi:null-pointer-p kb)
        (wlr-seat-keyboard-notify-enter *seat* surface (cffi:null-pointer) 0 (cffi:null-pointer))
        (wlr-seat-keyboard-notify-enter
         *seat* surface
         (cffi:inc-pointer kb +off-keyboard-keycodes+)
         (cffi:mem-ref kb :size +off-keyboard-num-keycodes+)
         (cffi:inc-pointer kb +off-keyboard-modifiers+)))))

(defun sync-keyboard-focus ()
  "キーボードの持ち主を決めて seat に反映する: 占有 layer surface > フォーカス中のウィンドウ > なし。"
  (let ((surface (cond (*layer-focus*
                        (cffi:mem-ref (ls-surface *layer-focus*) :pointer +off-lsurf-surface+))
                       ((focused-or-nil) (win-surface *focused*)))))
    (if surface
        (keyboard-enter surface)
        (wlr-seat-keyboard-notify-clear-focus *seat*))
    (ime-focus-changed surface)))

(defun refocus ()
  "選択中のモニターのウィンドウのうち直近のものにフォーカスを移す。"
  (let ((vis (visible-windows)))
    (focus-window (or (find-if (lambda (w) (member w vis)) *mru*) (first vis)))))

(defun focus-window-warp (w)
  "キーボード操作で W にフォーカスする。カーソルが W の外にあれば W の中央へ移す
(マウスの下にフォーカスが移る設定で、すぐ元のウィンドウへ戻らないように)。"
  (focus-window w)
  (multiple-value-bind (cx cy) (cursor-pos)
    (unless (and (<= (win-x w) cx (+ (win-x w) (win-w w) -1))
                 (<= (win-y w) cy (+ (win-y w) (win-h w) -1)))
      (wlr-cursor-warp *cursor* (cffi:null-pointer)
                       (float (+ (win-x w) (floor (win-w w) 2)) 1d0)
                       (float (+ (win-y w) (floor (win-h w) 2)) 1d0))
      (process-cursor-motion 0))))

(defun focus-cycle (dir)
  (let* ((vis (visible-windows)) (n (length vis)))
    (when (> n 1)
      (let* ((i (or (position *focused* vis) 0))
             (j (mod (+ i dir) n)))
        (focus-window-warp (nth j vis))))))

(defun focus-next () (focus-cycle 1))
(defun focus-prev () (focus-cycle -1))

;;; ---------------------------------------------------------------- ウィンドウの出入り
(defvar *map-hooks* '()
  "ウィンドウが map されるとき (配置の前に) (lambda (win)) が呼ばれる。ルール用。")

(defun add-rule (&key app-id title floating workspace fullscreen fn)
  "app-id / title (部分一致の文字列) に合うウィンドウへ設定を適用する。
FN があればウィンドウを引数に呼ぶ。"
  (flet ((match (pattern value) (or (null pattern) (and value (search pattern value)))))
    (push (lambda (w)
            (when (and (match app-id (win-app-id w)) (match title (win-title w)))
              (when floating (setf (win-floating w) t))
              (when workspace (setf (win-ws w) workspace))
              (when fullscreen (setf (win-fullscreen w) t))
              (when fn (funcall fn w))))
          *map-hooks*)))

(defun place-floating (w)
  "浮動ウィンドウの初期位置: クライアントの希望サイズで、そのモニターの作業領域の中央。"
  (multiple-value-bind (ax ay aw ah) (usable-area (win-monitor w))
    (let* ((base (win-base w))
           (gw (+ (cffi:mem-ref base :int (+ +off-xdg-surface-geometry+ 8)) (* 2 *border*)))
           (gh (+ (cffi:mem-ref base :int (+ +off-xdg-surface-geometry+ 12)) (* 2 *border*)))
           (gw (if (< gw 50) 640 gw))
           (gh (if (< gh 50) 480 gh)))
      (setf (win-x w) (+ ax (floor (- aw gw) 2)) (win-y w) (+ ay (floor (- ah gh) 2))
            (win-w w) gw (win-h w) gh))))

(defun size-limits (w)
  "クライアントが宣言した (values min-w min-h max-w max-h)。0 は無指定。"
  (let ((tl (win-toplevel w)))
    (values (cffi:mem-ref tl :int32 +off-toplevel-min-width+)
            (cffi:mem-ref tl :int32 +off-toplevel-min-height+)
            (cffi:mem-ref tl :int32 +off-toplevel-max-width+)
            (cffi:mem-ref tl :int32 +off-toplevel-max-height+))))

(defun float-if-unfit (w)
  "タイルの枠に収まらない (固定サイズ、または最小サイズが枠より大きい) ウィンドウは浮動にする。
枠を無視してはみ出し、隣のウィンドウを隠すのを防ぐ。"
  (unless (or (win-floating w) (win-fullscreen w))
    (multiple-value-bind (minw minh maxw maxh) (size-limits w)
      (let ((cw (- (win-w w) (* 2 *border*))) (ch (- (win-h w) (* 2 *border*))))
        (when (or (and (plusp minw) (plusp minh) (= minw maxw) (= minh maxh)) ; 固定サイズ
                  (> minw cw) (> minh ch))
          (setf (win-floating w) t (win-w w) 0 (win-last-geometry w) nil)
          (place-floating w)
          (arrange))))))

(defvar *new-window-at* :last
  ":last = 新しいウィンドウはスタック (右) の末尾に出る / :first = マスター (左) に出る (dwm 風)")

(defun manage-window (w)
  (log-line "map ~a (~a)" (win-app-id w) (win-title w))
  (setf (win-mapped w) t
        (win-mon w) (and *selmon* (mon-name *selmon*))
        (win-ws w) (current-ws))
  (dolist (hook (reverse *map-hooks*))
    (handler-case (funcall hook w)
      (error (e) (format *error-output* "~&clwwm: map hook error: ~a~%" e))))
  (when (member (win-app-id w) *floating-app-ids* :test #'equal) (setf (win-floating w) t))
  (when (and (win-floating w) (zerop (win-w w))) (place-floating w))
  (if (eq *new-window-at* :first)
      (push w *windows*)
      (setf *windows* (append *windows* (list w))))
  (arrange)
  (float-if-unfit w)
  (when (visible-p w) (focus-window w)))

(defun unmanage-window (w)
  (when (win-mapped w)
    (log-line "unmap ~a (~a)" (win-app-id w) (win-title w))
    (setf (win-mapped w) nil)
    (when (and *grab* (eq w (grab-win *grab*))) (end-grab))
    (setf *windows* (remove w *windows*)
          *mru* (remove w *mru*))
    (when (eq w *focused*)
      (setf *focused* nil)
      (refocus))
    (arrange)))

;;; ---------------------------------------------------------------- アクション
(defun focused-or-nil () (and *focused* (visible-p *focused*) *focused*))

(defun close-focused ()
  (let ((w (focused-or-nil)))
    (when w (wlr-xdg-toplevel-send-close (win-toplevel w)))))

(defun toggle-floating (&optional (w (focused-or-nil)))
  (when w
    (setf (win-floating w) (not (win-floating w)))
    (arrange)))

(defun set-fullscreen (w on)
  (let ((on (and on t)))
    (cond
      ((and on (not (win-fullscreen w)))
       (setf (win-saved-geo w) (list (win-x w) (win-y w) (win-w w) (win-h w))))
      ((and (not on) (win-fullscreen w) (win-saved-geo w))
       ;; 浮動ウィンドウは全画面前の位置とサイズに戻す
       (destructuring-bind (x y ww hh) (win-saved-geo w)
         (setf (win-x w) x (win-y w) y (win-w w) ww (win-h w) hh))))
    (setf (win-fullscreen w) on
          (win-last-geometry w) nil
          (win-sent-w w) nil (win-sent-h w) nil)
    (wlr-xdg-toplevel-set-fullscreen (win-toplevel w) on)
    (when on (wlr-scene-node-raise-to-top (win-container w)))
    (arrange)))

(defun toggle-fullscreen ()
  (let ((w (focused-or-nil)))
    (when w (set-fullscreen w (not (win-fullscreen w))))))

(defun zoom ()
  "フォーカス中のウィンドウをマスターにする。"
  (let ((w (focused-or-nil)))
    (when w
      (setf *windows* (cons w (remove w *windows*)))
      (arrange))))

(defun swap-cycle (dir)
  (let* ((w (focused-or-nil)) (vis (visible-windows)) (n (length vis)))
    (when (and w (> n 1))
      (let* ((i (position w vis)) (other (nth (mod (+ i dir) n) vis))
             (pw (position w *windows*)) (po (position other *windows*)))
        (rotatef (nth pw *windows*) (nth po *windows*))
        (arrange)))))

(defun adjust-mfact (d)
  (setf *mfact* (max 0.1 (min 0.9 (+ *mfact* d))))
  (arrange))

(defun adjust-nmaster (d)
  (setf *nmaster* (max 1 (+ *nmaster* d)))
  (arrange))

(defun toggle-monocle ()
  "モノクル (1 つずつ全面) とタイルを切り替える。"
  (setf *layout* (if (eq *layout* :monocle) :tile :monocle))
  (arrange))

(defun cycle-layout ()
  (setf *layout* (ecase *layout* (:tile :monocle) (:monocle :float) (:float :tile)))
  (arrange))

(defun focus-and-show (w)
  "W のあるモニターとワークスペースへ移って、W にフォーカスする。"
  (let ((m (win-monitor w)))
    (when m
      (setf *selmon* m
            (mon-ws m) (win-ws w))
      (arrange)
      (focus-window-warp w))))

(defun pull-window (w)
  "W を、フォーカス中のフレーム (タイルの 1 枠) へ持ってきてフォーカスする。
今そこにいるウィンドウとは入れ替わる (W のいた場所へ行く) ので、枠の数は変わらない。
フォーカス中のウィンドウがなければ、W を今のモニター・ワークスペースへ移すだけ。"
  (let ((f (focused-or-nil)))
    (cond ((eq f w) (focus-window-warp w))
          ((null f) (when *selmon* (move-to-monitor w *selmon*) (focus-window w)))
          (t (let ((fmon (win-mon f)) (fws (win-ws f)) (pf (position f *windows*)) (pw (position w *windows*)))
               (setf (win-mon f) (win-mon w) (win-ws f) (win-ws w)
                     (win-mon w) fmon (win-ws w) fws)
               (rotatef (nth pf *windows*) (nth pw *windows*))
               (setf (win-last-geometry w) nil (win-last-geometry f) nil)
               (arrange)
               (focus-window-warp w))))))

(defun run-or-focus (app-id command &key pull)
  "app-id が APP-ID のウィンドウがすでにあれば (直近に使ったものを) 前面に出してフォーカスする。
PULL なら、フォーカス中のフレーム (タイルの枠) へそのウィンドウを持ってきてフォーカスする。
なければ COMMAND を起動する。"
  (let ((w (or (find-if (lambda (w) (equal (win-app-id w) app-id)) *mru*)
               (find-window-by-app-id app-id))))
    (cond ((null w) (spawn command))
          (pull (pull-window w))
          (t (focus-and-show w)))))

(defun view-workspace (n)
  "選択中のモニターのワークスペースを N にする。"
  (when (and *selmon* (<= 1 n *workspace-count*))
    (setf (mon-ws *selmon*) n)
    (arrange)
    (refocus)))

(defun adjacent-monitor (dir)
  "選択中のモニターから DIR (1 / -1) 個隣のモニター。1 つしかなければ NIL。"
  (let ((n (length *monitors*)))
    (when (and *selmon* (> n 1))
      (nth (mod (+ (position *selmon* *monitors*) dir) n) *monitors*))))

(defun focus-monitor (dir)
  "隣のモニターへ移る。カーソルもそのモニターの中央へ移す。"
  (let ((m (adjacent-monitor dir)))
    (when m
      (setf *selmon* m)
      (multiple-value-bind (x y w h) (mon-box m)
        (wlr-cursor-warp *cursor* (cffi:null-pointer)
                         (float (+ x (floor w 2)) 1d0) (float (+ y (floor h 2)) 1d0)))
      (refocus))))

(defun move-to-monitor (w m)
  "W をモニター M の現在のワークスペースへ移す。"
  (setf (win-mon w) (mon-name m)
        (win-ws w) (mon-ws m)
        (win-last-geometry w) nil)
  (when (win-floating w)
    ;; 浮動ウィンドウは新しいモニターの中央へ
    (multiple-value-bind (ax ay aw ah) (usable-area m)
      (setf (win-w w) (min (win-w w) aw)
            (win-h w) (min (win-h w) ah)
            (win-x w) (+ ax (floor (- aw (win-w w)) 2))
            (win-y w) (+ ay (floor (- ah (win-h w)) 2)))))
  (arrange))

(defun send-to-monitor (dir &optional (w (focused-or-nil)))
  "W を隣のモニターへ送る。"
  (let ((m (adjacent-monitor dir)))
    (when (and w m)
      (move-to-monitor w m)
      (refocus))))

(defun update-win-monitor (w)
  "W の中心があるモニターを W の持ち主にする (ドラッグ移動のあと用)。"
  (let ((m (monitor-at (+ (win-x w) (floor (win-w w) 2)) (+ (win-y w) (floor (win-h w) 2)))))
    (when (and m (not (eq m (win-monitor w))))
      (setf (win-mon w) (mon-name m) (win-ws w) (mon-ws m))
      (setf *selmon* m)
      (arrange))))

(defun send-to-workspace (n &optional (w (focused-or-nil)))
  (when (and w (<= 1 n *workspace-count*))
    (setf (win-ws w) n)
    (arrange)
    (refocus)))

(defun quit ()
  (when *display* (wl-display-terminate *display*)))

(defun child-environment ()
  "子プロセス用の環境。コンポジタ自身が使う LD_LIBRARY_PATH は引き継がない
(Nix の開発シェル / ラッパが wlroots を見つけるために設定したもので、他アプリには不要)。"
  (remove-if (lambda (s) (uiop:string-prefix-p "LD_LIBRARY_PATH=" s)) (sb-ext:posix-environ)))

(defun spawn (command)
  "COMMAND (文字列: sh -c で実行 / リスト: そのまま exec) を起動する。"
  (let ((argv (if (stringp command) (list "sh" "-c" command) command)))
    (sb-ext:run-program (first argv) (rest argv) :search t :wait nil
                        :input nil :output nil :error nil :environment (child-environment))))

;;; ---------------------------------------------------------------- キーバインド
(defconstant +mod-shift+ 1)
(defconstant +mod-ctrl+ 4)
(defconstant +mod-alt+ 8)
(defconstant +mod-logo+ 64)

(defvar *mod* +mod-alt+ "Mod キーの修飾マスク (起動時に決定。ネスト実行時は Alt、実機は Logo)")
(defvar *bindings* '() "(mask use-mod-p keysym function spec doc) のリスト")

(defun parse-binding (spec)
  "\"Mod+Shift+q\" -> (values mask use-mod-p keysym)"
  (let* ((parts (uiop:split-string spec :separator "+"))
         (key (car (last parts)))
         (mask 0) use-mod)
    (dolist (m (butlast parts))
      (cond ((string-equal m "Mod") (setf use-mod t))
            ((string-equal m "Shift") (setf mask (logior mask +mod-shift+)))
            ((or (string-equal m "Ctrl") (string-equal m "Control")) (setf mask (logior mask +mod-ctrl+)))
            ((string-equal m "Alt") (setf mask (logior mask +mod-alt+)))
            ((or (string-equal m "Super") (string-equal m "Logo")) (setf mask (logior mask +mod-logo+)))
            (t (error "unknown modifier ~s in ~s" m spec))))
    (let ((sym (xkb-keysym-from-name key 0)))
      (when (zerop sym) (error "unknown keysym ~s in ~s" key spec))
      (values mask use-mod (xkb-keysym-to-lower sym)))))

(defun unbind (spec)
  (multiple-value-bind (mask use-mod sym) (parse-binding spec)
    (setf *bindings* (remove-if (lambda (b) (and (= (first b) mask) (eq (second b) use-mod)
                                                  (= (third b) sym)))
                                *bindings*))))

(defun bind (spec fn &optional doc)
  "SPEC (例: \"Mod+Shift+q\") に FN (引数なし) を割り当てる。同じキーは上書き。
DOC はショートカット一覧 (Mod+Shift+/) に出す説明。"
  (unbind spec)
  (multiple-value-bind (mask use-mod sym) (parse-binding spec)
    (push (list mask use-mod sym fn spec doc) *bindings*)
    spec))

(defun dispatch-binding (mods sym)
  "MODS/SYM に束縛があれば実行して T を返す。"
  (let ((mods (logand mods (logior +mod-shift+ +mod-ctrl+ +mod-alt+ +mod-logo+))))
    (dolist (b *bindings* nil)
      (destructuring-bind (mask use-mod bsym fn &rest rest) b
        (declare (ignore rest))
        (when (and (= bsym sym)
                   (= mods (logior mask (if use-mod *mod* 0))))
          (log-line "key: ~a" (fifth b))
          (funcall fn)
          (return t))))))

(defvar *help-command*
  "ghostty --gtk-single-instance=false --class=clwwm.help --title=ショートカット --window-width=90 --window-height=36 -e sh -c 'cat ~a; read _'"
  "ショートカット一覧を出すコマンド。~a が一覧のファイル名になる。浮動ウィンドウで開く (app-id が clwwm.help のもの)。")
(defvar *help-app-id* "clwwm.help")
(defvar *floating-app-ids* '() "必ず浮動ウィンドウにする app-id (toggle-popup-terminal が登録する)")

(defun runtime-dir () (or (uiop:getenv "XDG_RUNTIME_DIR") "/tmp"))

(defun find-window-by-app-id (app-id)
  (find app-id *windows* :key #'win-app-id :test #'equal))

(defun toggle-popup-terminal (app-id command file-name write-fn)
  "APP-ID の浮動ターミナルを開く。すでに開いていれば閉じる。
WRITE-FN が (runtime-dir)/FILE-NAME に書いた内容を、COMMAND (~a がそのパス) で表示する。"
  (pushnew app-id *floating-app-ids* :test #'equal)
  (let ((open (find-window-by-app-id app-id)))
    (if open
        (wlr-xdg-toplevel-send-close (win-toplevel open))
        (let ((file (format nil "~a/~a" (runtime-dir) file-name)))
          (with-open-file (out file :direction :output :if-exists :supersede :external-format :utf-8)
            (funcall write-fn out))
          (spawn (format nil command file))))))

(defun mod-name () (if (= *mod* +mod-alt+) "Alt" "Super"))

(defun key-label (spec doc)
  "一覧に出すキー表記: Mod を実際のキー名に、keysym 名を記号に直す。"
  (let ((s (uiop:frob-substrings spec '("Mod") (mod-name))))
    (loop for (from . to) in '(("slash" . "/") ("comma" . ",") ("period" . ".") ("semicolon" . ";") ("colon" . ":"))
          do (setf s (uiop:frob-substrings s (list from) to)))
    (if (and (search "1-9" doc) (uiop:string-suffix-p s "1"))
        (format nil "~a1-9" (subseq s 0 (1- (length s))))
        s)))

(defun help-text ()
  "登録済みのバインドを 1 行ずつの文字列にする (説明のあるものだけ)。"
  (with-output-to-string (s)
    (format s "  clwwm ショートカット  (Mod = ~a)~%~%" (mod-name))
    (dolist (b (reverse *bindings*))
      (destructuring-bind (mask use-mod sym fn spec doc) b
        (declare (ignore mask use-mod sym fn))
        (when doc
          (format s "  ~22a ~a~%" (key-label spec doc) doc))))
    (format s "~%  [Enter] で閉じる~%")))

(defun show-help ()
  "ショートカット一覧を浮動ウィンドウで開く。すでに開いていれば閉じる。"
  (toggle-popup-terminal *help-app-id* *help-command* "clwwm-help.txt"
                         (lambda (out) (write-string (help-text) out))))

(defun install-default-bindings ()
  (setf *bindings* '())
  (bind "Mod+r" (lambda () (run-or-focus *terminal-app-id* *terminal*))
        "ターミナルを開く (すでにあればフォーカス)")
  (bind "Mod+w" (lambda () (run-or-focus *browser-app-id* *browser*))
        "ブラウザを開く (すでにあればフォーカス)")
  (bind "Mod+e" (lambda () (run-or-focus *editor-app-id* *editor*))
        "エディタを開く (すでにあればフォーカス)")
  (bind "Mod+Alt+r" (lambda () (run-or-focus *terminal-app-id* *terminal* :pull t))
        "ターミナルをフォーカス中のフレームへ持ってくる (なければ開く)")
  (bind "Mod+Alt+w" (lambda () (run-or-focus *browser-app-id* *browser* :pull t))
        "ブラウザをフォーカス中のフレームへ持ってくる (なければ開く)")
  (bind "Mod+Alt+e" (lambda () (run-or-focus *editor-app-id* *editor* :pull t))
        "エディタをフォーカス中のフレームへ持ってくる (なければ開く)")
  (bind "Mod+d" (lambda () (spawn *launcher*)) "ランチャーを開く")
  (bind "Mod+p" #'cycle-output-mode "表示するモニターを切り替える (メインのみ / 両方 / サブのみ)")
  (bind "Mod+Shift+slash" #'show-help "このショートカット一覧を開く / 閉じる")
  (bind "Mod+colon" #'show-eval-prompt "Lisp の式を評価する")
  (bind "Mod+Shift+semicolon" #'show-eval-prompt)      ; US 配列で : を出すキー (一覧には出さない)
  (bind "Print" #'screenshot-region "スクリーンショット (範囲を選ぶ)")
  (bind "Ctrl+Print" #'screenshot-screen "スクリーンショット (画面)")
  (bind "Alt+Print" #'screenshot-window "スクリーンショット (ウィンドウ)")
  (bind "Mod+k" #'close-focused "フォーカス中のウィンドウを閉じる")
  (bind "Mod+Shift+e" #'graceful-quit "全ウィンドウを閉じて clwwm を終了する (残っていれば終了しない)")
  (bind "Mod+Ctrl+Shift+e" #'quit "clwwm を強制終了する (ウィンドウを閉じずに)")
  (bind "Mod+j" #'focus-next "次のウィンドウへフォーカス")
  (bind "Mod+Shift+Tab" #'focus-prev "前のウィンドウへフォーカス")
  (bind "Mod+Tab" #'focus-next "次のウィンドウへフォーカス")
  (bind "Mod+Shift+j" (lambda () (swap-cycle 1)) "次のウィンドウと入れ替える")
  (bind "Mod+Shift+k" (lambda () (swap-cycle -1)) "前のウィンドウと入れ替える")
  (bind "Mod+Shift+Return" #'zoom "マスター (左の大きい領域) にする")
  (bind "Mod+Shift+h" (lambda () (adjust-mfact -0.05)) "マスター領域を狭くする")
  (bind "Mod+Shift+l" (lambda () (adjust-mfact 0.05)) "マスター領域を広くする")
  (bind "Mod+l" #'show-window-picker "ウィンドウの一覧を出して、フォーカスするものを選ぶ")
  (bind "Mod+Shift+i" (lambda () (adjust-nmaster 1)) "マスターのウィンドウ数を増やす")
  (bind "Mod+Shift+o" (lambda () (adjust-nmaster -1)) "マスターのウィンドウ数を減らす")
  (bind "Mod+space" #'cycle-layout "レイアウトを切り替える (タイル / モノクル / 浮動)")
  (bind "Mod+o" #'toggle-monocle "最大化表示 (モノクル) とタイル (分割) 表示を切り替える")
  (bind "Mod+Shift+r" #'reload "ソースと設定を再読み込みする")
  (bind "Mod+f" #'toggle-fullscreen "全画面にする / 戻す")
  (bind "Mod+Shift+space" #'toggle-floating "浮動 / タイルを切り替える")
  (bind "Mod+comma" (lambda () (focus-monitor -1)) "前のモニターへ移る")
  (bind "Mod+period" (lambda () (focus-monitor 1)) "次のモニターへ移る")
  (bind "Mod+Shift+comma" (lambda () (send-to-monitor -1)) "ウィンドウを前のモニターへ送る")
  (bind "Mod+Shift+period" (lambda () (send-to-monitor 1)) "ウィンドウを次のモニターへ送る")
  (loop for n from 1 to 9
        do (let ((n n))
             (bind (format nil "Mod+~d" n) (lambda () (view-workspace n))
                   (and (= n 1) "ワークスペース 1-9 を表示する"))
             (bind (format nil "Mod+Shift+~d" n) (lambda () (send-to-workspace n))
                   (and (= n 1) "ウィンドウをワークスペース 1-9 へ送る")))))

;;; ---------------------------------------------------------------- REPL 用の便利関数
(defun windows ()
  "全ウィンドウの一覧 (REPL 用)。"
  (loop for w in *windows* for i from 0
        do (format t "~:[ ~;*~] ~d ~a~%" (eq w *focused*) i w))
  (values))
