;;;; ウィンドウ管理の中核: 状態、フレーム、配置、フォーカス、キーバインド
;;;;
;;;; 状態はすべて特殊変数。REPL (Swank) から直接観察・変更できる。
(in-package #:clwwm)

;;; ---------------------------------------------------------------- 設定値
(defvar *terminal* "ghostty --gtk-single-instance=false")
(defvar *terminal-app-id* "com.mitchellh.ghostty" "*terminal* のウィンドウの app-id (Mod+r で、あればフォーカスする)")
(defvar *browser* "vivaldi")
(defvar *browser-app-id* "vivaldi-stable" "Mod+w で、あればフォーカスする")
(defvar *editor* "emacs")
(defvar *floating-app-ids* '() "必ず浮動ウィンドウにする app-id")
(defvar *editor-app-id* "emacs" "Mod+e で、あればフォーカスする")
(defvar *gap* 8)
(defvar *border* 2)
(defvar *border-corner-length* nil
  "数値なら、枠を四隅だけ (各隅から縦横それぞれこの長さ、ピクセル) に描く。NIL なら全周に描く。")
(defvar *layout* :tile "現在の表示: :tile (フレーム分割) / :monocle (フォーカス中のフレームのウィンドウだけを画面いっぱいに)")
(defvar *focus-follows-mouse* t)
(defvar *background-color* '(0.12 0.14 0.20 1.0))
(defvar *border-color-focused* '(0.36 0.56 0.96 1.0))
(defvar *border-color-unfocused* '(0.25 0.27 0.33 1.0))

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
(defvar *cursor* nil "wlr_cursor* (input.lisp で作る。wm.lisp のカーソル移動でも使うのでここで宣言する)")
(defvar *layer-trees* (make-array 4 :initial-element nil)
  "層ごとの scene tree (添字は +tree-*+。ウィンドウは bottom と top の間)")
(defconstant +tree-background+ 0)
(defconstant +tree-bottom+ 1)
(defconstant +tree-top+ 2)
(defconstant +tree-overlay+ 3)

(defstruct (win (:conc-name win-))
  toplevel base surface container tree borders
  (x 0) (y 0) (w 0) (h 0)
  ;; ws は未使用 (ワークスペースは廃止)。reload では構造体のスロットを減らせないので残している
  (ws 1) mon floating fullscreen mapped
  sent-w sent-h
  last-geometry saved-geo)

(defvar *windows* '() "map 済みウィンドウ (全モニター)。")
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
  "モニター (出力ごとに 1 つ)。フレームの木はモニターごとに持つ (*frame-roots*)。WS は未使用で、reload のために残している。
OUTPUT は抜かれている間 NIL。構造体は名前で残るので、再接続 / VT 復帰で状態が戻る。
USABLE は layer-shell の exclusive zone を引いた (x y w h) (NIL なら出力全体)。
ACTIVE は画面に使っている (レイアウトに入っている) とき T。接続されていても Mod+Alt+P で切ると NIL。"
  name output (ws 1) usable
  active scene-output frame-listener)
(defvar *monitor-table* (make-hash-table :test 'equal) "出力名 -> mon (抜けても残る)")
(defvar *monitors* '() "使っているモニター (接続順。先頭がプライマリ)")
(defvar *all-monitors* '() "接続されている全モニター (使っていないものも含む、接続順)")
(defvar *selmon* nil "選択中のモニター: 新しいウィンドウが開き、フレーム操作が効く")
(defstruct (lsurf (:conc-name ls-))
  "layer-shell の surface。surface = wlr_layer_surface_v1*, scene = その scene 要素。"
  surface scene layer)
(defun ls-output (ls) (cffi:mem-ref (ls-surface ls) :pointer +off-lsurf-output+))
(defun ls-tree (ls) (cffi:mem-ref (ls-scene ls) :pointer +off-scene-lsurf-tree+))
(defvar *layer-focus* nil "キーボードフォーカスを占有している layer surface (あれば)")

;; 画面ロック (ext-session-lock-v1)。処理は lock.lisp
(defvar *lock-state* nil "NIL (ロックしていない) / :locked。ロッククライアントが落ちても :locked のまま。")
(defvar *lock* nil "生きているロッククライアントの wlr_session_lock_v1* (なければ NIL)")
(defvar *lock-sent* nil "*lock* に locked を送ったか")
(defvar *lock-surfaces* '() "ロック surface (lock-surf) のリスト")
(defvar *lock-tree* nil "最前面の scene tree。ロック中だけ表示する")
(defvar *lock-rect* nil "*lock-tree* の中の、全出力を覆う目隠しの矩形")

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

(defun win-title (w)
  (let ((p (cffi:mem-ref (win-toplevel w) :pointer +off-toplevel-title+)))
    (unless (cffi:null-pointer-p p) (cffi:foreign-string-to-lisp p))))

(defun win-app-id (w)
  (let ((p (cffi:mem-ref (win-toplevel w) :pointer +off-toplevel-app-id+)))
    (unless (cffi:null-pointer-p p) (cffi:foreign-string-to-lisp p))))

(defmethod print-object ((w win) s)
  (print-unreadable-object (w s :type t)
    (format s "~a ~a ~dx~d+~d+~d~:[~; float~]~:[~; full~]"
            (or (win-app-id w) (win-title w) "?") (win-mon w)
            (win-w w) (win-h w) (win-x w) (win-y w) (win-floating w) (win-fullscreen w))))


;;; ---------------------------------------------------------------- フレーム (stumpwm 風)
;;; モニターごとにフレームの二分木を持つ。葉がフレームで、ウィンドウを重ねて持つ (先頭が表示される)。
;;; 内部ノードは :stack (a が上、b が下) か :side (a が左、b が右)。RATIO は a が占める割合。
;;; フレームに入るのはタイルのウィンドウだけ。浮動ウィンドウは入らない。
(defstruct (tile-frame (:conc-name fr-))
  parent (kind :leaf) (ratio 0.5) a b wins borders rect)

(defmethod print-object ((f tile-frame) s)
  ;; 親子が互いを指すので、既定の印字だと REPL で無限に再帰する
  (print-unreadable-object (f s :type t)
    (format s "~a~@[ ~a~]~@[ wins=~a~]" (fr-kind f) (fr-rect f) (length (fr-wins f)))))

(defvar *frame-roots* (make-hash-table :test 'equal) "モニター名 -> フレーム木の根")
(defvar *focus-frames* (make-hash-table :test 'equal) "モニター名 -> フォーカス中のフレーム (葉)")
(defvar *win-frames* (make-hash-table :test 'eq) "ウィンドウ -> それが入っているフレーム")

(defun fr-leaf-p (f) (eq (fr-kind f) :leaf))

(defun fr-root (f)
  (loop while (fr-parent f) do (setf f (fr-parent f)))
  f)

(defun fr-leaves (f)
  "F 以下の葉を、上/左から順に。"
  (if (fr-leaf-p f)
      (list f)
      (append (fr-leaves (fr-a f)) (fr-leaves (fr-b f)))))

(defun mon-root (m)
  (or (gethash (mon-name m) *frame-roots*)
      (setf (gethash (mon-name m) *frame-roots*) (make-tile-frame))))

(defun frame-mon (f)
  "フレーム F があるモニター。"
  (let ((root (fr-root f)))
    (find-if (lambda (m) (eq (mon-root m) root)) *monitors*)))

(defun focus-frame (&optional (m *selmon*))
  "モニター M のフォーカス中のフレーム (葉)。"
  (when m
    (let ((f (gethash (mon-name m) *focus-frames*)))
      (if (and f (fr-leaf-p f) (eq (fr-root f) (mon-root m)))
          f
          (setf (gethash (mon-name m) *focus-frames*) (first (fr-leaves (mon-root m))))))))

(defun win-frame (w) (gethash w *win-frames*))

(defun frame-remove (w)
  (let ((f (win-frame w)))
    (when f
      (setf (fr-wins f) (remove w (fr-wins f)))
      (remhash w *win-frames*))))

(defun frame-add (w f &key (front t))
  "W をフレーム F に入れる。FRONT なら表示される先頭に、そうでなければ裏に。"
  (frame-remove w)
  (setf (fr-wins f) (if front (cons w (fr-wins f)) (append (fr-wins f) (list w)))
        (gethash w *win-frames*) f))

(defun ensure-framed (w)
  "タイルのウィンドウは必ずどれかのフレームに入れ、浮動 / 未表示のものは外す。
モニターが 1 つもない間 (サスペンドや VT 切り替えで出力が全部消えている間) は、今のフレームのままにする。
外すと、出力が戻ったときに全部フォーカス中のフレームに入ってしまう。"
  (let ((m (win-monitor w)) (f (win-frame w)))
    (cond ((null m) nil)
          ((or (win-floating w) (not (win-mapped w)))
           (when f (frame-remove w)))
          ((and f (fr-leaf-p f) (eq (fr-root f) (mon-root m))))
          (t (frame-add w (focus-frame m) :front (eq w *focused*))))))

(defun visible-p (w)
  (and (win-mapped w)
       (let ((m (win-monitor w)) (f (win-frame w)))
         (and m
              (or (null f) (win-floating w)
                  (and (eq w (first (fr-wins f)))
                       (or (not (eq *layout* :monocle))
                           (eq f (focus-frame m)))))))))

(defun visible-windows (&optional (m *selmon*))
  "モニター M に見えているウィンドウ。"
  (remove-if-not (lambda (w) (and (visible-p w) (eq (win-monitor w) m))) *windows*))

;;; ---------------------------------------------------------------- 描画ヘルパ
(defun color-array (color fn)
  (cffi:with-foreign-object (c :float 4)
    (loop for i from 0 for v in color
          do (setf (cffi:mem-aref c :float i) (float v 1.0f0)))
    (funcall fn c)))

(defun set-border-color (rects focused)
  "枠の矩形 RECTS をフォーカス中 / そうでない色にする。"
  (color-array (if focused *border-color-focused* *border-color-unfocused*)
               (lambda (c) (dolist (r rects) (wlr-scene-rect-set-color r c)))))

(defun update-borders (w)
  (set-border-color (win-borders w) (eq w *focused*)))

(defun place-border-rects (rects x y w h bw)
  "枠の矩形を、外形 (x y w h)・太さ BW の枠として並べる。
8 本 (make-borders) なら四隅の横棒 4 本と縦棒 4 本で、*border-corner-length* が数値なら各隅から
その長さだけ、NIL なら辺の半分ずつ (= 全周) を描く。4 本 (上 下 左 右) は再読み込み前に作った枠。"
  (flet ((put (r rx ry rw rh)
           (wlr-scene-rect-set-size r (max 0 rw) (max 0 rh))
           (wlr-scene-node-set-position r rx ry)))
    (if (= (length rects) 4)
        (destructuring-bind (top bottom left right) rects
          (put top x y w bw)
          (put bottom x (+ y h (- bw)) w bw)
          (put left x (+ y bw) bw (- h (* 2 bw)))
          (put right (+ x w (- bw)) (+ y bw) bw (- h (* 2 bw))))
        (destructuring-bind (tl tr bl br lt lb rt rb) rects
          (let* ((c *border-corner-length*)
                 ;; 横棒: 左半分と右半分 (隅だけなら c まで)
                 (wl (floor w 2)) (wr (- w wl))
                 (hl (if c (min c wl) wl)) (hr (if c (min c wr) wr))
                 ;; 縦棒: 横棒の間の高さを上半分と下半分に (隅だけなら、横棒と合わせて c まで)
                 (ih (max 0 (- h (* 2 bw)))) (it (floor ih 2)) (ib (- ih it))
                 (vt (if c (min (max 0 (- c bw)) it) it)) (vb (if c (min (max 0 (- c bw)) ib) ib)))
            (put tl x y hl bw)
            (put tr (+ x w (- hr)) y hr bw)
            (put bl x (+ y h (- bw)) hl bw)
            (put br (+ x w (- hr)) (+ y h (- bw)) hr bw)
            (put lt x (+ y bw) bw vt)
            (put lb x (+ y h (- bw) (- vb)) bw vb)
            (put rt (+ x w (- bw)) (+ y bw) bw vt)
            (put rb (+ x w (- bw)) (+ y h (- bw) (- vb)) bw vb))))))

(defun upgrade-borders (w)
  "再読み込み前に作った 4 本の枠を、8 本 (四隅を描ける形) に作り直す。"
  (when (= (length (win-borders w)) 4)
    (mapc #'wlr-scene-node-destroy (win-borders w))
    (setf (win-borders w) (make-borders (win-container w)))
    (update-borders w)))

(defun set-geometry (w x y width height &optional (border *border*))
  "W の外形 (枠を含む) を設定する。BORDER は枠の太さ (フルスクリーンなら常に 0)。"
  (let* ((bw (if (win-fullscreen w) 0 border))
         (cw (max 1 (- width (* 2 bw))))
         (ch (max 1 (- height (* 2 bw))))
         (key (list x y width height bw *border-corner-length*)))
    (when (equal key (win-last-geometry w))
      (return-from set-geometry))
    (setf (win-last-geometry w) key)
    (setf (win-x w) x (win-y w) y (win-w w) width (win-h w) height)
    (wlr-scene-node-set-position (win-container w) x y)
    (wlr-scene-node-set-position (win-tree w) bw bw)
    (upgrade-borders w)
    (place-border-rects (win-borders w) 0 0 width height bw)
    (dolist (r (win-borders w))
      (wlr-scene-node-set-enabled r (plusp bw)))
    (unless (and (eql (win-sent-w w) cw) (eql (win-sent-h w) ch))
      (setf (win-sent-w w) cw (win-sent-h w) ch)
      (wlr-xdg-toplevel-set-size (win-toplevel w) cw ch))))

;;; ---------------------------------------------------------------- レイアウト
(defun layout-frames (f x y w h)
  "F 以下の全ノードに矩形 (x y w h) を割り当てる。"
  (setf (fr-rect f) (list x y w h))
  (case (fr-kind f)
    (:stack (let ((h1 (round (* h (fr-ratio f)))))
              (layout-frames (fr-a f) x y w h1)
              (layout-frames (fr-b f) x (+ y h1) w (- h h1))))
    (:side (let ((w1 (round (* w (fr-ratio f)))))
             (layout-frames (fr-a f) x y w1 h)
             (layout-frames (fr-b f) (+ x w1) y (- w w1) h)))))

(defun inset (rect d)
  (destructuring-bind (x y w h) rect
    (list (+ x d) (+ y d) (max 1 (- w (* 2 d))) (max 1 (- h (* 2 d))))))

(defun update-frame-border (leaf rect show focused)
  "空のフレームの枠線 (ウィンドウがあるフレームはウィンドウ自身の枠を使う)。"
  (cond
    ((not show)
     (dolist (r (fr-borders leaf)) (wlr-scene-node-set-enabled r nil)))
    (t
     (when (= (length (fr-borders leaf)) 4) (destroy-frame-borders leaf)) ; 再読み込み前の 4 本
     (unless (fr-borders leaf)
       (setf (fr-borders leaf) (make-borders (aref *layer-trees* +tree-bottom+))))
     (apply #'place-border-rects (fr-borders leaf) (append rect (list *border*)))
     (set-border-color (fr-borders leaf) focused)
     (dolist (r (fr-borders leaf)) (wlr-scene-node-set-enabled r t)))))

(defun destroy-frame-borders (f)
  (dolist (r (fr-borders f)) (wlr-scene-node-destroy r))
  (setf (fr-borders f) nil))

(defun update-frame-colors ()
  "フォーカスが移ったとき、空のフレームの枠の色だけを付け直す。"
  (dolist (m *monitors*)
    (let ((ff (focus-frame m)))
      (dolist (leaf (fr-leaves (mon-root m)))
        (when (fr-borders leaf)
          (set-border-color (fr-borders leaf) (and (eq m *selmon*) (eq leaf ff))))))))

(defun arrange-monitor (m)
  "モニター M のフレームとウィンドウを配置し直す。"
  (multiple-value-bind (ax ay aw ah) (usable-area m)
    (when (and (plusp aw) (plusp ah))
      (let* ((area (list ax ay aw ah))
             (vis (visible-windows m))
             (half (floor *gap* 2))
             (monocle (eq *layout* :monocle))
             (root (mon-root m))
             (ff (focus-frame m))
             ;; フレームが 1 つだけのときと、モノクル (見えるのはフォーカス中のフレームだけ) のときは、
             ;; フォーカスの場所が自明なので枠を出さない
             (no-border (or monocle (eq (fr-kind root) :leaf)))
             (bw (if no-border 0 *border*)))
        (apply #'layout-frames root (inset area half))
        (multiple-value-bind (fx fy fw fh) (mon-box m)
          (dolist (w vis)
            (when (win-fullscreen w) (set-geometry w fx fy fw fh))))
        (dolist (leaf (fr-leaves root))
          (let* ((rect (if monocle (inset area *gap*) (inset (fr-rect leaf) half)))
                 (front (first (fr-wins leaf)))
                 (shown (or (not monocle) (eq leaf ff))))
            (when (and front shown (visible-p front) (not (win-fullscreen front)))
              (set-geometry front (first rect) (second rect) (third rect) (fourth rect) bw))
            (update-frame-border leaf rect (and shown (null front) (not no-border))
                                 (and (eq m *selmon*) (eq leaf ff)))))
        (dolist (w vis)
          (when (and (win-floating w) (not (win-fullscreen w)))
            (set-geometry w (win-x w) (win-y w) (win-w w) (win-h w))))))))

(defvar *arrange-pending* nil
  "出力が消えたあとの配置し直しを、イベントループが空いたときに予約済みか (server.lisp)。予約中は arrange しない。")

(defun arrange ()
  "全モニターのフレームとウィンドウを配置し直す。"
  (when *arrange-pending* (return-from arrange))
  (dolist (w *windows*) (ensure-framed w))
  (dolist (w *windows*)
    (wlr-scene-node-set-enabled (win-container w) (visible-p w)))
  (mapc #'arrange-monitor *monitors*)
  (hide-inactive-frame-borders)
  (update-layer-visibility))

(defun hide-inactive-frame-borders ()
  "使っていない (切った / 抜いた) モニターの空のフレームの枠を消す。
そのモニターが使われていたときに描いた枠が、残ったまま別のモニターの上に出ないように。"
  (maphash (lambda (name root)
             (unless (find name *monitors* :key #'mon-name :test #'equal)
               (dolist (leaf (fr-leaves root))
                 (update-frame-border leaf nil nil nil))))
           *frame-roots*))


;;; ---------------------------------------------------------------- フォーカス
(defun win-parent-window (w)
  "W の親 (xdg-toplevel の parent) のウィンドウ。なければ NIL。"
  (let ((p (cffi:mem-ref (win-toplevel w) :pointer +off-toplevel-parent+)))
    (unless (cffi:null-pointer-p p)
      (find-if (lambda (o) (cffi:pointer-eq (win-toplevel o) p)) *windows*))))

(defun raise-window (w)
  "W を最前面に出し、その子 (ダイアログやプレビュー) をさらにその上に出す。
子が親の裏に隠れると、frame callback が来なくなり、vsync で present を待つクライアント
(wgpu の Fifo など) はアプリ全体が止まって、親へのキー入力も描画も進まなくなる。"
  (wlr-scene-node-raise-to-top (win-container w))
  (dolist (c *windows*)
    (when (and (not (eq c w)) (eq (win-parent-window c) w))
      (raise-window c))))

(defun focus-window (w &key (raise t))
  "W にキーボードフォーカスを与える (NIL ならフォーカス解除)。RAISE が NIL なら前面に出さない
(マウスの下に移っただけのフォーカスで、重なったウィンドウが入れ替わらないように)。
W がフレームの裏にいれば、そのフレームの前面に出す。"
  (let* ((old *focused*) (f (and w (win-frame w))) (m (and f (frame-mon f))))
    (when (and m (not (win-floating w)))
      (let ((before (focus-frame m)))
        (setf (gethash (mon-name m) *focus-frames*) f)
        (when (or (not (eq w (first (fr-wins f))))
                  (and (eq *layout* :monocle) (not (eq f before))))
          (frame-add w f)
          (arrange))))
    (unless (eq old w)
      (setf *focused* w)
      (when old
        (wlr-xdg-toplevel-set-activated (win-toplevel old) nil)
        (update-borders old)))
    (when w
      (setf *selmon* (or (win-monitor w) *selmon*)
            *mru* (cons w (remove w *mru*)))
      (when raise (raise-window w))
      (wlr-xdg-toplevel-set-activated (win-toplevel w) t)
      (update-borders w))
    (update-frame-colors)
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
  "キーボードの持ち主を決めて seat に反映する: 占有 layer surface > フォーカス中のウィンドウ > なし。
ロック中はロック surface だけ (なければなし)。"
  (let ((surface (cond ((locked-p) (lock-focus-surface))
                       (*layer-focus*
                        (cffi:mem-ref (ls-surface *layer-focus*) :pointer +off-lsurf-surface+))
                       ((focused-or-nil) (win-surface *focused*)))))
    (if surface
        (keyboard-enter surface)
        (wlr-seat-keyboard-notify-clear-focus *seat*))
    (ime-focus-changed surface)))

(defun refocus ()
  "選択中のモニターのフォーカス中のフレームの、前面のウィンドウにフォーカスを移す。
フレームが空なら、フォーカスを外して空のフレームに留まる。"
  (let ((ff (focus-frame)))
    (focus-window (and ff (first (fr-wins ff))))))

(defun point-in-rect-p (px py x y w h)
  (and (<= x px) (< px (+ x w)) (<= y py) (< py (+ y h))))

(defvar *cursor-moved-hook* nil
  "カーソルが動くたびに (マウスでも、キー操作によるワープでも) 引数なしで呼ばれる関数。NIL なら何もしない。")

(defun cursor-moved ()
  (when *cursor-moved-hook* (funcall *cursor-moved-hook*)))

(defun warp-cursor-into (x y w h)
  "カーソルが矩形 (x y w h) の外にあれば、矩形の中央へ移し、その下の surface へポインタを送り直す。
フォーカスは動かさない (キー操作で決めたフォーカスを、まだ古い大きさで描いているウィンドウの上に
カーソルが載ったせいで奪い返されないように。マウスの下へのフォーカス移動は、実際のマウスの動きだけが起こす)。"
  (multiple-value-bind (cx cy) (cursor-pos)
    (unless (point-in-rect-p cx cy x y w h)
      (wlr-cursor-warp *cursor* (cffi:null-pointer)
                       (float (+ x (floor w 2)) 1d0)
                       (float (+ y (floor h 2)) 1d0))
      (update-drag-icon)
      (cursor-moved)
      (multiple-value-bind (nx ny) (cursor-pos)
        (update-pointer-focus nx ny 0)))))

(defun win-contains-p (w x y)
  "カーソル (X, Y) が、コンポジタが W に割り当てた矩形の中にあるとき T。
(クライアントが描いているバッファの大きさではなく、配置の結果で判定する)"
  (point-in-rect-p x y (win-x w) (win-y w) (win-w w) (win-h w)))

(defun win-hit-p (w surface x y)
  "カーソル (X, Y) の下の SURFACE を、W へのポインタ操作として扱ってよいとき T。
W 本体の surface は、コンポジタが割り当てた矩形の中にあるときだけ (古い大きさのバッファを描いている最中のはみ出しを除く)。
ポップアップやサブサーフェスは、矩形の外にはみ出していても W のもの。"
  (or (not (cffi:pointer-eq surface (win-surface w)))
      (win-contains-p w x y)))

(defun focus-under-pointer (w surface cx cy &key click)
  "カーソル (CX, CY) の下にフォーカスを移す: ウィンドウ W (SURFACE を描いている) の上ならそのウィンドウ、
空のフレームの上ならそのフレーム。CLICK ならクリックなので、フォーカス済みでも前面に出す。"
  (cond ((and w (visible-p w) (win-hit-p w surface cx cy))
         (when (or click (not (eq w *focused*)))
           (focus-window w :raise click)))
        (t (focus-empty-frame-at cx cy))))

(defun focus-window-warp (w)

  "キーボード操作で W にフォーカスする。カーソルが W の外にあれば W の中央へ移す。"
  (focus-window w)
  (warp-cursor-into (win-x w) (win-y w) (win-w w) (win-h w)))

(defun focus-leaf (f &key warp)
  "フレーム F (葉) にフォーカスを移す。前面のウィンドウがあればそれにフォーカスし、空ならフォーカスを外す。"
  (let ((m (frame-mon f)))
    (when m
      (setf *selmon* m
            (gethash (mon-name m) *focus-frames*) f)
      (arrange)
      (let ((w (first (fr-wins f))))
        (if w (focus-window w :raise nil) (focus-window nil)))
      (when (and warp (fr-rect f))
        (apply #'warp-cursor-into (fr-rect f))))))

(defun focus-next-frame (&optional (dir 1))
  "次 (DIR=-1 なら前) のフレームへフォーカスする。"
  (let* ((m *selmon*) (leaves (and m (fr-leaves (mon-root m)))) (n (length leaves)))
    (when (> n 1)
      (let ((i (or (position (focus-frame m) leaves) 0)))
        (focus-leaf (nth (mod (+ i dir) n) leaves) :warp t)))))

(defun focus-empty-frame-at (cx cy)
  "(CX, CY) が空のフレームの上なら、そのフレームにフォーカスする (マウスでフレームを選ぶ)。"
  (let ((m (monitor-at cx cy)))
    (when (and m (not (eq *layout* :monocle)))
      (flet ((inside (l) (and (fr-rect l) (apply #'point-in-rect-p cx cy (fr-rect l)))))
        (let ((ff (focus-frame m)))
          ;; 動くたびに呼ばれるので、すでにフォーカス中の空のフレームの上なら木を調べない
          (unless (and (eq m *selmon*) ff (null (fr-wins ff)) (inside ff))
            (let ((leaf (find-if (lambda (l) (and (null (fr-wins l)) (inside l)))
                                 (fr-leaves (mon-root m)))))
              (when leaf (focus-leaf leaf)))))))))

(defun focus-cycle (dir)
  "フォーカス中のフレームの中で、裏のウィンドウを前面に出す (DIR=1 次 / -1 前)。"
  (let* ((f (focus-frame)) (ws (and f (fr-wins f))))
    (when (rest ws)
      (setf (fr-wins f) (if (plusp dir)
                            (append (rest ws) (list (first ws)))
                            (cons (car (last ws)) (butlast ws))))
      (arrange)
      (focus-window-warp (first (fr-wins f))))))

(defun focus-last ()
  "直前にフォーカスしていたウィンドウにフォーカスする (もう一度呼ぶと元に戻る)。
フレームの裏にいれば、そのフレームの前面に出す。"
  (let ((w (find-if (lambda (x) (and (not (eq x *focused*)) (win-mapped x))) *mru*)))
    (when w (focus-and-show w))))

(defun focus-next () (focus-cycle 1))

(defun focus-prev () (focus-cycle -1))

;;; Alt+Tab: 全モニターのウィンドウを、最近使った順に回す。
;;; Alt を押している間は途中のウィンドウを順番に見せるだけで、履歴 (*mru*) もフレームの中の順番も変えない。
;;; Alt を離したところで、そのとき見えているウィンドウに決まる。
(defvar *switch* nil
  "Alt+Tab で回している最中の状態: (候補 位置 開始時の*mru* フレームの順番 フォーカス中のフレーム)")

(defun switch-candidates ()
  "回す候補: 表示中のモニターにいる、親を持たないウィンドウ。最近使った順で、履歴にないものは後ろ。"
  (remove-if-not (lambda (w) (and (win-mapped w) (win-monitor w) (win-main-p w)))
                 (remove-duplicates (append *mru* *windows*) :from-end t)))

(defun switch-restore ()
  "回し始めたときのフレームの中の順番と、フォーカス中のフレームに戻す
(途中で見せたウィンドウが、それぞれのフレームの前面に残らないように)。"
  (destructuring-bind (cands i mru orders focus-frames) *switch*
    (declare (ignore cands i mru))
    (loop for (f . ws) in orders
          ;; 回している間にウィンドウが増えたり減ったりしたフレームはそのまま
          when (and (= (length ws) (length (fr-wins f)))
                    (every (lambda (w) (member w (fr-wins f))) ws))
            do (setf (fr-wins f) (copy-list ws)))
    (clrhash *focus-frames*)
    (maphash (lambda (k v) (setf (gethash k *focus-frames*) v)) focus-frames)))

(defun switch-window (&optional (dir 1))
  "Alt+Tab: 最近使った順で次 (DIR=-1 なら前) のウィンドウを見せる。Alt を離すと決まる。"
  (unless *switch*
    (let ((cands (switch-candidates)))
      (when (rest cands)
        (let ((ff (make-hash-table :test 'equal)))
          (maphash (lambda (k v) (setf (gethash k ff) v)) *focus-frames*)
          (setf *switch*
                (list cands (or (position *focused* cands) -1) (copy-list *mru*)
                      (loop for m in *monitors*
                            append (mapcar (lambda (f) (cons f (copy-list (fr-wins f))))
                                           (fr-leaves (mon-root m))))
                      ff))))))
  (when *switch*
    (destructuring-bind (cands i mru &rest rest) *switch*
      (declare (ignore rest))
      (let* ((live (remove-if-not (lambda (w) (member w *windows*)) cands))
             (n (length live)))
        (if (< n 2)
            (setf *switch* nil)
            (let* ((cur (if (and (<= 0 i) (< i (length cands))) (nth i cands) nil))
                   (j (mod (+ (or (position cur live) (if (plusp dir) 0 1)) dir) n))
                   (w (nth j live)))
              (setf (first *switch*) live
                    (second *switch*) j)
              (switch-restore)
              (arrange)
              (focus-and-show w)
              (setf *mru* mru)))))))

(defun switch-finish ()
  "Alt を離したとき: 見えているウィンドウを履歴の先頭にして、回すのをやめる。"
  (when *switch*
    (setf *switch* nil)
    (when *focused*
      (setf *mru* (cons *focused* (remove *focused* *mru*))))))

;;; ---------------------------------------------------------------- ウィンドウの出入り
(defvar *map-hooks* '()
  "ウィンドウが map されるとき (配置の前に) (lambda (win)) が呼ばれる。ルール用。")

(defun add-rule (&key app-id title floating workspace fullscreen fn)
  "app-id / title (部分一致の文字列) に合うウィンドウへ設定を適用する。
FN があればウィンドウを引数に呼ぶ。WORKSPACE は互換のために受け取るだけで、使わない (ワークスペースは廃止した)。"
  (declare (ignore workspace))
  (flet ((match (pattern value) (or (null pattern) (and value (search pattern value)))))
    (push (lambda (w)
            (when (and (match app-id (win-app-id w)) (match title (win-title w)))
              (when floating (setf (win-floating w) t))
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

;;; 浮動ウィンドウの位置と大きさを覚える。閉じたときの外形 (枠を含む) を app-id と title の組で覚え、
;;; 同じ組のウィンドウが次に浮動で開いたら、クライアントの希望より優先してそこに置く。
;;; (Wayland ではクライアントが自分の位置を知ることも決めることもできないので、覚えるのはコンポジタの役目)
(defvar *remember-floating-geometry* t "NIL なら浮動ウィンドウの位置と大きさを覚えない。")
(defvar *floating-geometry-file* :default
  "覚えた位置と大きさの保存先。再起動しても残る。NIL ならファイルに保存しない。
:default なら XDG_STATE_HOME (なければ ~/.local/state) の clwwm/floating-geometry.lisp。")

(defun floating-geometry-file ()
  "保存先のパス (NIL なら保存しない)。:default のパスは使うときに決める
(読み込んだときに決めると、Nix のビルド環境の HOME (/build) が実行ファイルに残ってしまう)。"
  (if (eq *floating-geometry-file* :default)
      (merge-pathnames "clwwm/floating-geometry.lisp"
                       (or (uiop:getenv-absolute-directory "XDG_STATE_HOME")
                           (merge-pathnames ".local/state/" (user-homedir-pathname))))
      *floating-geometry-file*))
(defvar *floating-geometry-limit* 200 "覚えておく組の数 (古いものから忘れる)。")
(defvar *floating-geometry* :unloaded
  "覚えた外形: ((app-id title) x y w h) のリスト (新しい順)。:unloaded ならまだファイルから読んでいない。")

(defun floating-geometry-key (w) (list (or (win-app-id w) "") (or (win-title w) "")))

(defun floating-geometry ()
  (when (eq *floating-geometry* :unloaded)
    (let ((file (floating-geometry-file)))
      (setf *floating-geometry*
            (or (and file (probe-file file)
                     (handler-case
                         (with-open-file (in file :external-format :utf-8)
                           (with-standard-io-syntax
                             (let ((*read-eval* nil)) (read in nil nil))))
                       (error (e) (log-line "clwwm: ~a を読めない: ~a" file e) nil)))
                '()))))
  *floating-geometry*)

(defun save-floating-geometry ()
  (let ((file (floating-geometry-file)))
    (when file
      (handler-case
          (progn
            (ensure-directories-exist file)
            (with-open-file (out file :direction :output :if-exists :supersede :external-format :utf-8)
              (with-standard-io-syntax (prin1 *floating-geometry* out) (terpri out))))
        (error (e) (log-line "clwwm: ~a に書けない: ~a" file e))))))

(defun remember-floating-geometry (w)
  "閉じる浮動ウィンドウ W の外形を覚える (全画面なら全画面にする前の外形)。"
  (when (and *remember-floating-geometry* (win-floating w))
    (destructuring-bind (x y ww hh)
        (if (win-fullscreen w)
            (or (win-saved-geo w) '(0 0 0 0))
            (list (win-x w) (win-y w) (win-w w) (win-h w)))
      (when (and (plusp ww) (plusp hh))
        (let ((key (floating-geometry-key w)))
          (setf *floating-geometry*
                (let ((l (cons (list key x y ww hh)
                               (remove key (floating-geometry) :key #'first :test #'equal))))
                  (subseq l 0 (min (length l) *floating-geometry-limit*))))
          (save-floating-geometry))))))

(defun restore-floating-geometry (w)
  "W と同じ app-id と title の浮動ウィンドウを覚えていて、その中心が今あるモニターの上なら、そこに置いて T。"
  (when *remember-floating-geometry*
    (let ((e (find (floating-geometry-key w) (floating-geometry) :key #'first :test #'equal)))
      (when e
        (destructuring-bind (x y ww hh) (rest e)
          (let* ((cx (+ x (floor ww 2))) (cy (+ y (floor hh 2)))
                 (m (find-if (lambda (m)
                               (multiple-value-bind (bx by bw bh) (mon-box m)
                                 (point-in-rect-p cx cy bx by bw bh)))
                             *monitors*)))
            (when m
              (setf (win-mon w) (mon-name m)
                    (win-x w) x (win-y w) y (win-w w) ww (win-h w) hh)
              t)))))))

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
      (let* ((bw (or (fifth (win-last-geometry w)) *border*))
             (cw (- (win-w w) (* 2 bw))) (ch (- (win-h w) (* 2 bw))))
        (when (or (and (plusp minw) (plusp minh) (= minw maxw) (= minh maxh)) ; 固定サイズ
                  (> minw cw) (> minh ch))
          (set-floating w t)
          (setf (win-w w) 0 (win-last-geometry w) nil)
          (place-floating w)
          (arrange))))))

(defun manage-window (w)
  (log-line "map ~a (~a)" (win-app-id w) (win-title w))
  (setf (win-mapped w) t
        (win-mon w) (and *selmon* (mon-name *selmon*)))
  (dolist (hook (reverse *map-hooks*))
    (handler-case (funcall hook w)
      (error (e) (format *error-output* "~&clwwm: map hook error: ~a~%" e))))
  (when (member (win-app-id w) *floating-app-ids* :test #'equal) (setf (win-floating w) t))
  (when (and (win-floating w) (zerop (win-w w)))
    (or (restore-floating-geometry w) (place-floating w)))
  (setf *windows* (append *windows* (list w)))
  ;; 新しいウィンドウは、フォーカス中のフレームの前面に出る
  (when (and *selmon* (not (win-floating w)))
    (frame-add w (focus-frame *selmon*)))
  (arrange)
  (float-if-unfit w)
  (when (visible-p w) (focus-window w)))

(defun unmanage-window (w)
  (when (win-mapped w)
    (log-line "unmap ~a (~a)" (win-app-id w) (win-title w))
    (remember-floating-geometry w)
    (setf (win-mapped w) nil)
    (when (and *grab* (eq w (grab-win *grab*))) (end-grab))
    (frame-remove w)
    (setf *windows* (remove w *windows*)
          *mru* (remove w *mru*))
    (arrange)
    (when (eq w *focused*)
      (setf *focused* nil)
      (refocus))))

;;; ---------------------------------------------------------------- アクション
(defun focused-or-nil () (and *focused* (visible-p *focused*) *focused*))

(defun close-focused ()
  (let ((w (focused-or-nil)))
    (when w (wlr-xdg-toplevel-send-close (win-toplevel w)))))

(defun set-floating (w on)
  "W を浮動 / タイルにする。タイルになるときは、そのモニターのフォーカス中のフレームに入る。
(配置し直しは呼び出し側。ウィンドウの map 前は使わない)"
  (setf (win-floating w) (and on t))
  (ensure-framed w))

(defun toggle-floating (&optional (w (focused-or-nil)))
  (when w
    (set-floating w (not (win-floating w)))
    (arrange)))


;; ffi.lisp は reload の対象外なので、ここで宣言する
(defwl "wl_client_get_credentials" wl-client-get-credentials :void
  (client :pointer) (pid :pointer) (uid :pointer) (gid :pointer))

(defun x11-window-p (w)
  "W が X11 アプリのウィンドウ (クライアントが xwayland-satellite) なら T。"
  (cffi:with-foreign-objects ((pid :int) (uid :uint32) (gid :uint32))
    (wl-client-get-credentials
     (wl-resource-get-client (cffi:mem-ref (win-surface w) :pointer +off-surface-resource+))
     pid uid gid)
    ;; comm は 15 文字で切れている。Nix のラッパー経由だと先頭に . が付く
    (let ((comm (ignore-errors
                 (with-open-file (in (format nil "/proc/~d/comm" (cffi:mem-ref pid :int)))
                   (read-line in nil)))))
      (and comm (search "xwayland-sat" comm) t))))

(defun fullscreen-keeps-size-p (w)
  "W を全画面にしても、クライアントに送る大きさが今と変わらないなら T。"
  (multiple-value-bind (x y mw mh) (mon-box (win-monitor w))
    (declare (ignore x y))
    (and (eql (win-sent-w w) mw) (eql (win-sent-h w) mh))))

(defvar *fullscreen-nudged* '() "1px 縮めて、全画面にするのを待っているウィンドウ (nudge-into-fullscreen)")

(defun set-fullscreen (w on)
  (setf *fullscreen-nudged* (remove w *fullscreen-nudged*))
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
    (when on (raise-window w))
    (arrange)))

;;; X11 アプリの全画面: 全画面にしても大きさが変わらないとき (フレームが 1 つだけ、またはモノクルのとき) は、
;;; X サーバが ConfigureNotify を送らない。すると Wine は、枠とタイトルバーの分の余白を計算し直さず、
;;; 描画領域がその分だけ小さいまま残る (黒い砂漠)。先に 1px だけ縮めて、大きさが変わるようにする。
;;; キー操作のときだけ行う。全画面にしてから縮めたり、アプリからの要求のたびに縮めたりすると、
;;; Wine が全画面の取り消しと要求を繰り返して止まらなくなる。
(defvar *fullscreen-nudge-ms* 150
  "X11 のウィンドウを 1px 縮めてから全画面にするまでの時間 (ミリ秒)。NIL なら縮めずに全画面にする。")
(defvar *fullscreen-nudge-timer* nil)

(defun finish-fullscreen-nudges ()
  "縮めておいたウィンドウを全画面にする。待つ間に閉じたものは飛ばす。"
  (dolist (w (shiftf *fullscreen-nudged* '()))
    (when (member w *windows*) (set-fullscreen w t))))

(cffi:defcallback fullscreen-nudge-callback :int ((data :pointer))
  (declare (ignore data))
  (handler-case (finish-fullscreen-nudges)
    (serious-condition (e) (format *error-output* "~&clwwm: fullscreen error: ~a~%" e)))
  0)

(defun nudge-into-fullscreen (w)
  "W を 1px 縮め、*fullscreen-nudge-ms* 後に全画面にする。続けて送ると 1 回の configure にまとまるので、間を空ける。"
  (unless *fullscreen-nudge-timer*
    (setf *fullscreen-nudge-timer*
          (wl-event-loop-add-timer (wl-display-get-event-loop *display*)
                                   (cffi:callback fullscreen-nudge-callback)
                                   (cffi:null-pointer))))
  (pushnew w *fullscreen-nudged*)
  (wlr-xdg-toplevel-set-size (win-toplevel w) (win-sent-w w) (max 1 (1- (win-sent-h w))))
  (wl-event-source-timer-update *fullscreen-nudge-timer* *fullscreen-nudge-ms*))

(defun toggle-fullscreen ()
  (let ((w (focused-or-nil)))
    (cond ((null w))
          ((and *fullscreen-nudge-ms* (not (win-fullscreen w))
                (fullscreen-keeps-size-p w) (x11-window-p w))
           (nudge-into-fullscreen w))
          (t (set-fullscreen w (not (win-fullscreen w)))))))

(defun toggle-monocle ()
  "モノクル (1 つずつ全面) とタイルを切り替える。"
  (setf *layout* (if (eq *layout* :monocle) :tile :monocle))
  (arrange))

(defun focus-and-show (w)
  "W があるモニターへ移り、W がフレームの裏にいれば前面に出して、フォーカスする。"
  (when (win-monitor w)
    (focus-window-warp w)))

(defun pull-window (w)
  "W を、フォーカス中のフレームの前面へ持ってきてフォーカスする。
元のフレームには、その裏にいたウィンドウが出る (なければ空になる)。浮動ウィンドウはフォーカスするだけ。"
  (let ((m *selmon*))
    (cond ((null m) nil)
          ((win-floating w) (focus-and-show w))
          (t (setf (win-mon w) (mon-name m)
                   (win-last-geometry w) nil)
             (frame-add w (focus-frame m))
             (arrange)
             (focus-window-warp w)))))

;;; フレームの操作
(defun frame-absorb (to from)
  "FROM のウィンドウを全部、TO の裏に回す。"
  (dolist (w (copy-list (fr-wins from)))
    (frame-add w to :front nil)))

(defun leave-full-view ()
  "モノクルと、選択中のモニターの全画面を解除する。何か解除したら T。
フレームの分割 / 削除のキーは、解除したときはそれだけで終わる (画面いっぱいの表示の裏で、
見えないまま分割されないように。もう一度押せば操作する)。"
  (let ((released nil))
    (when (eq *layout* :monocle)
      (setf *layout* :tile released t))
    (dolist (w (copy-list *windows*))
      (when (and (win-fullscreen w) (eq (win-monitor w) *selmon*))
        (set-fullscreen w nil)
        (setf released t)))
    (when released (arrange))
    released))

(defun split-frame
 (kind)

  "フォーカス中のフレームを分割する。KIND が :stack なら上下、:side なら左右。
今のウィンドウは元 (上/左) のフレームに残り、新しい空のフレーム (下/右) にフォーカスが移る。"
  (let ((f (focus-frame)))
    (when (and f (not (leave-full-view)))
      (let ((a (make-tile-frame :parent f))
            (b (make-tile-frame :parent f)))
        (frame-absorb a f)
        (destroy-frame-borders f)
        (setf (fr-kind f) kind (fr-ratio f) 0.5 (fr-a f) a (fr-b f) b)
        (focus-leaf b :warp t)))))

(defun delete-frame ()
  "フォーカス中のフレームを消す。中のウィンドウは、隣のフレームの裏に回る。最後の 1 つは消せない。"
  (let* ((f (focus-frame)) (p (and f (fr-parent f))))
    (when (and p (not (leave-full-view)))
      (let* ((s (if (eq (fr-a p) f) (fr-b p) (fr-a p)))
             (target (first (fr-leaves s)))
             (g (fr-parent p)))
        (frame-absorb target f)
        (destroy-frame-borders f)
        ;; 兄弟 S が親 P の場所に入る。F は木から外れる (parent を切れば、
        ;; *focus-frames* に残っていても focus-frame が無効と判定する)
        (setf (fr-parent s) g
              (fr-parent f) nil)
        (if g
            (if (eq (fr-a g) p) (setf (fr-a g) s) (setf (fr-b g) s))
            (maphash (lambda (k v) (when (eq v p) (setf (gethash k *frame-roots*) s)))
                     *frame-roots*))
        (focus-leaf target :warp t)))))

(defun only-frame ()
  "フォーカス中のフレームだけを残す。ほかのフレームのウィンドウは、このフレームの裏に回る。"
  (let* ((f (focus-frame)) (m (and f (frame-mon f))))
    (when (and m (fr-parent f) (not (leave-full-view)))
      (dolist (leaf (fr-leaves (mon-root m)))
        (unless (eq leaf f)
          (frame-absorb f leaf)
          (destroy-frame-borders leaf)))
      ;; F が新しい根になる。古い木の葉は別の根につながるので、*focus-frames* に残っても無効になる
      (setf (fr-parent f) nil
            (gethash (mon-name m) *frame-roots*) f)
      (focus-leaf f :warp t))))

(defun resize-frame
 (kind delta)
  "フォーカス中のフレームを広げる (DELTA が負なら狭める)。KIND は :side (幅) か :stack (高さ)。"
  (let ((f (focus-frame)))
    (loop for node = f then p
          for p = (and node (fr-parent node))
          while p
          do (when (eq (fr-kind p) kind)
               (setf (fr-ratio p)
                     (max 0.1 (min 0.9 (+ (fr-ratio p) (if (eq node (fr-a p)) delta (- delta))))))
               (arrange)
               (return)))))

(defvar *double-press-seconds* 1.0
  "run-or-focus のキー (Mod+r など) をこの秒数以内にもう一度押すと、そのウィンドウを最初のキーを押したときの
フレームへ持ってくる (2 回押し)。")

(defvar *last-run-or-focus* nil
  "直前の run-or-focus: (app-id 時刻 押す前のフォーカス中のフレーム ウィンドウ)。2 回押しの判定用。")

(defun now-seconds ()
  (/ (get-internal-real-time) (float internal-time-units-per-second 1.0)))

(defun double-press-p (app-id w)
  "直前に同じキーで W にフォーカスしていて、まだ W にフォーカスがあり、間隔が短いとき T。"
  (destructuring-bind (&optional last-id time origin last-win) *last-run-or-focus*
    (declare (ignore origin))
    (and last-id (equal last-id app-id) (eq last-win w) (eq w *focused*)
         (< (- (now-seconds) time) *double-press-seconds*))))

(defun win-main-p (w)
  "W が親を持たない (ダイアログやプレビューなど、ほかのウィンドウの子でない) か。"
  (cffi:null-pointer-p (cffi:mem-ref (win-toplevel w) :pointer +off-toplevel-parent+)))

(defun find-window-if (pred)
  "PRED に合うウィンドウ。親のないもの (アプリの本体) を優先し、その中で直近に使ったもの。"
  (flet ((pick (main-only)
           (flet ((ok (w) (and (funcall pred w) (or (not main-only) (win-main-p w)))))
             (or (find-if #'ok *mru*) (find-if #'ok *windows*)))))
    (or (pick t) (pick nil))))

(defun find-app-window (app-id)
  "app-id が APP-ID のウィンドウ。親のないもの (アプリの本体) を優先し、その中で直近に使ったもの。"
  (find-window-if (lambda (w) (equal (win-app-id w) app-id))))

(defun next-app-window (app-id)
  "フォーカス中のウィンドウが APP-ID の本体で、ほかにも本体があるとき、その次のもの。なければ NIL。
順番は開いた順 (*windows*) で、最後の次は最初に戻る (*mru* の順だと、フォーカスのたびに並びが変わって 2 つの間を往復してしまう)。"
  (let* ((ws (remove-if-not (lambda (w) (and (equal (win-app-id w) app-id) (win-main-p w))) *windows*))
         (tail (member *focused* ws)))
    (when (and tail (rest ws))
      (or (second tail) (first ws)))))

(defun run-or-focus (app-id command &key pull)
  "app-id が APP-ID のウィンドウがすでにあれば (本体を優先し、直近に使ったものを) 前面に出してフォーカスする。
ほかのアプリや空のフレームから移ってきて、すぐにもう一度押すと (*double-press-seconds*)、押す前にいたフレームへそのウィンドウを持ってくる。
それ以外で、すでにそのアプリにフォーカスしていて、ウィンドウが複数あれば、押すたびに次のウィンドウへ回る (開いた順)。
PULL なら、最初から、フォーカス中のフレームへそのウィンドウを持ってくる。
なければ COMMAND を起動する。"
  (let* ((w (find-app-window app-id))
         (next (next-app-window app-id))
         (origin (and w (double-press-p app-id w) (third *last-run-or-focus*))))
    (cond ((null w) (spawn command))
          (pull (pull-window (or next w)))
          ;; もう押す前のフレームにいるなら、持ってくるものがないので、巡回に回す
          ((and origin (fr-leaf-p origin) (frame-mon origin) (not (eq origin (win-frame w))))
           (setf *last-run-or-focus* nil)
           (focus-leaf origin)
           (pull-window w))
          ;; 巡回の途中は 2 回押しにしない (続けて押しても回り続けるように)
          (next (setf *last-run-or-focus* nil)
                (focus-and-show next))
          (t (setf *last-run-or-focus* (list app-id (now-seconds) (focus-frame) w))
             (focus-and-show w)))))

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
      (cursor-moved)
      (refocus))))

(defun move-to-monitor (w m)
  "W をモニター M のフォーカス中のフレームへ移す。"
  (setf (win-mon w) (mon-name m)
        (win-last-geometry w) nil)
  (unless (win-floating w) (frame-add w (focus-frame m)))
  (when (win-floating w)
    ;; 浮動ウィンドウは新しいモニターの中央へ
    (multiple-value-bind (ax ay aw ah) (usable-area m)
      (setf (win-w w) (min (win-w w) aw)
            (win-h w) (min (win-h w) ah)
            (win-x w) (+ ax (floor (- aw (win-w w)) 2))
            (win-y w) (+ ay (floor (- ah (win-h w)) 2)))))
  (arrange))

;;; Mod+Alt+P でモニターを切ると、そこのウィンドウは残りのモニターへ移る。そのとき元の場所を覚えておき、
;;; モニターが戻ったら元のフレーム (と重なりの順) へ戻す。浮動ウィンドウはモニターの中での位置へ戻す。
(defstruct (displaced (:conc-name dp-))
  "移す前の場所。HOME は元のモニター名、FRAME と INDEX は元のフレームとその中の順番 (浮動なら NIL)、
X Y は元のモニターの左上からの位置、W H は大きさ。DEST は移した先のモニター名。"
  home frame index x y w h dest)

(defvar *displaced* (make-hash-table :test 'eq :weakness :key)
  "モニターを切ったために移したウィンドウ -> displaced")

(defun displace-windows (from to)
  "モニター FROM を切るために、そこのウィンドウをモニター TO へ移す。元の場所を覚えておく。
FROM はもう *monitors* にないが、出力はまだレイアウトにある (位置を読める) うちに呼ぶ。
先に全部を覚えてから移す (1 つ移すと arrange が走り、残りも TO のフレームへ入ってしまうため)。"
  (let ((ws (remove-if-not (lambda (w) (equal (win-mon w) (mon-name from))) *windows*)))
    (multiple-value-bind (mx my) (mon-box from)
      (dolist (w ws)
        (let ((f (win-frame w)))
          (setf (gethash w *displaced*)
                (make-displaced :home (mon-name from)
                                :frame (and f (not (win-floating w)) f)
                                :index (and f (position w (fr-wins f)))
                                :x (- (win-x w) mx) :y (- (win-y w) my) :w (win-w w) :h (win-h w)
                                :dest (mon-name to)))
          (log-line "displace ~a: ~a -> ~a (frame ~a, index ~a~:[~;, floating~])"
                    (win-app-id w) (mon-name from) (mon-name to)
                    (and f (position f (fr-leaves (mon-root from)))) (and f (position w (fr-wins f)))
                    (win-floating w)))))
    (dolist (w ws) (move-to-monitor w to))))

(defun frame-insert (w f index)
  "W をフレーム F の INDEX 番目 (先頭が表示される) に入れる。"
  (frame-remove w)
  (let ((i (min index (length (fr-wins f)))))
    (setf (fr-wins f) (append (subseq (fr-wins f) 0 i) (list w) (nthcdr i (fr-wins f)))
          (gethash w *win-frames*) f)))

(defun restore-displaced-windows (m)
  "モニター M を切ったときに移したウィンドウを、M の元の場所へ戻す。
移した先から別のモニターへ動かしたウィンドウ (と、元のフレームが消えたウィンドウのフレーム) はそのまま。"
  (let ((moved '()))
    (maphash (lambda (w d)
               (when (equal (dp-home d) (mon-name m))
                 (push (cons w d) moved)))
             *displaced*)
    ;; 元の順番の小さいものから入れると、重なりの順が元どおりになる
    (setf moved (sort moved #'< :key (lambda (wd) (or (dp-index (cdr wd)) 0))))
    (loop for (w . d) in moved
          do (remhash w *displaced*)
             (if (not (and (member w *windows*) (equal (win-mon w) (dp-dest d))))
                 (log-line "restore ~a: skipped (now on ~a, moved to ~a)" (win-app-id w) (win-mon w) (dp-dest d))
                 (progn
                   (setf (win-mon w) (mon-name m)
                         (win-last-geometry w) nil)
                   (cond ((win-floating w)
                          (multiple-value-bind (mx my) (mon-box m)
                            (setf (win-x w) (+ mx (dp-x d)) (win-y w) (+ my (dp-y d))
                                  (win-w w) (dp-w d) (win-h w) (dp-h d)))
                          (log-line "restore ~a: floating on ~a" (win-app-id w) (mon-name m)))
                         ((let ((f (dp-frame d)))
                            (and f (fr-leaf-p f) (eq (fr-root f) (mon-root m))))
                          (frame-insert w (dp-frame d) (dp-index d))
                          (log-line "restore ~a: ~a frame ~a, index ~a" (win-app-id w) (mon-name m)
                                    (position (dp-frame d) (fr-leaves (mon-root m))) (dp-index d)))
                         (t (frame-add w (focus-frame m) :front nil)
                            (log-line "restore ~a: frame gone, to the focused frame of ~a"
                                      (win-app-id w) (mon-name m)))))))
    (when moved (arrange))))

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
      (setf (win-mon w) (mon-name m))
      (setf *selmon* m)
      (arrange))))

(defun quit ()
  (when *display* (wl-display-terminate *display*)))

(defun child-environment ()
  "子プロセス用の環境。コンポジタ自身が使う LD_LIBRARY_PATH は引き継がない
(Nix の開発シェル / ラッパが wlroots を見つけるために設定したもので、他アプリには不要)。"
  (remove-if (lambda (s) (uiop:string-prefix-p "LD_LIBRARY_PATH=" s)) (sb-ext:posix-environ)))

(defun spawn (command &key input output directory)
  "COMMAND (文字列: sh -c で実行 / リスト: そのまま exec) を起動して、プロセスを返す (終わりは待たない)。
INPUT / OUTPUT はファイル名 (標準入力 / 標準出力。OUTPUT は上書き)。DIRECTORY は作業ディレクトリ。"
  (let ((argv (if (stringp command) (list "sh" "-c" command) command)))
    (sb-ext:run-program (first argv) (rest argv) :search t :wait nil
                        :input input :output output :if-output-exists :supersede
                        :directory directory
                        :error nil :environment (child-environment))))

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

(defun runtime-dir () (or (uiop:getenv "XDG_RUNTIME_DIR") "/tmp"))

(defun find-window-by-app-id (app-id)
  (find app-id *windows* :key #'win-app-id :test #'equal))

(defun mod-name () (if (= *mod* +mod-alt+) "Alt" "Super"))

(defun key-label (spec doc)
  "一覧に出すキー表記: Mod を実際のキー名に、keysym 名を記号に直す。"
  (let ((s (uiop:frob-substrings spec '("Mod") (mod-name))))
    (loop for (from . to) in '(("slash" . "/") ("comma" . ",") ("period" . ".") ("semicolon" . ";") ("colon" . ":"))
          do (setf s (uiop:frob-substrings s (list from) to)))
    (if (and (search "1-9" doc) (uiop:string-suffix-p s "1"))
        (format nil "~a1-9" (subseq s 0 (1- (length s))))
        s)))

(defun help-entries ()
  "ショートカット一覧の行: (キー表記 . 説明) のリスト。説明のあるものだけ、登録順。"
  (loop for (nil nil nil nil spec doc) in (reverse *bindings*)
        when doc collect (cons (key-label spec doc) doc)))

(defun install-default-bindings ()
  (setf *bindings* '())
  (bind "Mod+r" (lambda () (run-or-focus *terminal-app-id* *terminal*))
        "ターミナルを開く (すでにあればフォーカス、複数あれば巡回)")
  (bind "Mod+w" (lambda () (run-or-focus *browser-app-id* *browser*))
        "ブラウザを開く (すでにあればフォーカス、複数あれば巡回)")
  (bind "Mod+e" (lambda () (run-or-focus *editor-app-id* *editor*))
        "エディタを開く (すでにあればフォーカス、複数あれば巡回)")
  ;; シンボルで渡す: launcher.lisp を読まない (それより前の) reload でも、ここでエラーにならないように
  (bind "Mod+space" 'show-launcher "アプリ (起動中ならフォーカス) やコマンドのランチャーを開く")
  (bind "Mod+Alt+p" #'cycle-output-mode "表示するモニターを切り替える (メインのみ / 両方 / サブのみ)")
  (bind "Mod+Shift+slash" #'show-help "このショートカット一覧を開く / 閉じる")
  (bind "Mod+colon" #'show-eval-prompt "Lisp の式を評価する")
  (bind "Mod+Shift+semicolon" #'show-eval-prompt)      ; US 配列で : を出すキー (一覧には出さない)
  (bind "Print" #'screenshot-region "スクリーンショット (範囲を選ぶ)")
  (bind "Ctrl+Print" #'screenshot-screen "スクリーンショット (画面)")
  (bind "Alt+Print" #'screenshot-window "スクリーンショット (ウィンドウ)")
  (bind "Mod+k" #'close-focused "フォーカス中のウィンドウを閉じる")
  (bind "Mod+Shift+e" #'graceful-quit "全ウィンドウを閉じて clwwm を終了する (残っていれば終了しない)")
  (bind "Mod+Ctrl+Shift+e" #'quit "clwwm を強制終了する (ウィンドウを閉じずに)")
  (bind "Mod+j" #'focus-next-frame "次のフレームへフォーカス")
  (bind "Mod+q" #'focus-last "直前にフォーカスしていたウィンドウにフォーカスする (もう一度押すと戻る)")
  ;; Mod が Alt のとき (入れ子で動かしたとき) は、あとに書いた Mod+Tab のほうが効く
  (bind "Alt+Tab" #'switch-window "全ウィンドウを最近使った順に回す (Alt を離したところで決まる)")
  (bind "Alt+Shift+Tab" (lambda () (switch-window -1)) "全ウィンドウを最近使った順に逆に回す")
  (bind "Mod+Tab" #'focus-next "フレーム内の次のウィンドウを前面に出す")
  (bind "Mod+Shift+Tab" #'focus-prev "フレーム内の前のウィンドウを前面に出す")
  (bind "Mod+1" #'only-frame "今のフレームだけにする (ほかのフレームのウィンドウは裏に回る)")
  (bind "Mod+2" (lambda () (split-frame :stack)) "フレームを上下に分割する")
  (bind "Mod+3" (lambda () (split-frame :side)) "フレームを左右に分割する")
  (bind "Mod+4" #'delete-frame "フレームを消す (中のウィンドウは隣のフレームの裏に回る)")
  (bind "Mod+Shift+h" (lambda () (resize-frame :side -0.05)) "フレームを狭くする")
  (bind "Mod+Shift+l" (lambda () (resize-frame :side 0.05)) "フレームを広くする")
  (bind "Mod+Shift+j" (lambda () (resize-frame :stack 0.05)) "フレームを高くする")
  (bind "Mod+Shift+k" (lambda () (resize-frame :stack -0.05)) "フレームを低くする")
  (bind "Mod+l" #'show-window-picker "ウィンドウの一覧を出して、フォーカスするものを選ぶ")
  (bind "Mod+Alt+l" (lambda () (show-window-picker :pull t))
        "ウィンドウの一覧から選んで、フォーカス中のフレームへ持ってくる")
  (bind "Mod+o" #'toggle-monocle "フレームの分割はそのままで、今のフレームのウィンドウだけを画面いっぱいにする / 戻す")
  (bind "Mod+Shift+r" #'reload "ソースと設定を再読み込みする")
  (bind "Mod+f" #'toggle-fullscreen "全画面にする / 戻す")
  (bind "Mod+Shift+space" #'toggle-floating "浮動 / タイルを切り替える")
  (bind "Mod+comma" (lambda () (focus-monitor -1)) "前のモニターへ移る")
  (bind "Mod+period" (lambda () (focus-monitor 1)) "次のモニターへ移る")
  (bind "Mod+Shift+comma" (lambda () (send-to-monitor -1)) "ウィンドウを前のモニターへ送る")
  (bind "Mod+Shift+period" (lambda () (send-to-monitor 1)) "ウィンドウを次のモニターへ送る"))

;;; ---------------------------------------------------------------- REPL 用の便利関数
(defun windows ()
  "全ウィンドウの一覧 (REPL 用)。"
  (loop for w in *windows* for i from 0
        do (format t "~:[ ~;*~] ~d ~a~%" (eq w *focused*) i w))
  (values))
