;;;; clwwm 自身が描く画面 (ウィンドウ選択など) のための土台
;;;;
;;;; 文字は Pango + Cairo で画像 (ARGB32) に描き、その画像を wlr_buffer にして scene に置く。
;;;; wlroots には手元の画素から wlr_buffer を作る公開 API がないので、
;;;; wlr_buffer_impl (destroy / begin_data_ptr_access / end_data_ptr_access) を Lisp のコールバックで実装する。
(in-package #:clwwm)

;;; ---------------------------------------------------------------- C の関数 (ライブラリは ffi.lisp で開く)
(defwl "cairo_image_surface_create" cairo-image-surface-create :pointer (format :int) (w :int) (h :int))
(defwl "cairo_image_surface_get_data" cairo-image-surface-get-data :pointer (s :pointer))
(defwl "cairo_image_surface_get_stride" cairo-image-surface-get-stride :int (s :pointer))
(defwl "cairo_surface_flush" cairo-surface-flush :void (s :pointer))
(defwl "cairo_surface_destroy" cairo-surface-destroy :void (s :pointer))
(defwl "cairo_create" cairo-create :pointer (s :pointer))
(defwl "cairo_destroy" cairo-destroy :void (cr :pointer))
(defwl "cairo_set_source_rgba" cairo-set-source-rgba :void
  (cr :pointer) (r :double) (g :double) (b :double) (a :double))
(defwl "cairo_rectangle" cairo-rectangle :void (cr :pointer) (x :double) (y :double) (w :double) (h :double))
(defwl "cairo_arc" cairo-arc :void
  (cr :pointer) (xc :double) (yc :double) (r :double) (a1 :double) (a2 :double))
(defwl "cairo_new_sub_path" cairo-new-sub-path :void (cr :pointer))
(defwl "cairo_close_path" cairo-close-path :void (cr :pointer))
(defwl "cairo_fill" cairo-fill :void (cr :pointer))
(defwl "cairo_stroke" cairo-stroke :void (cr :pointer))
(defwl "cairo_set_line_width" cairo-set-line-width :void (cr :pointer) (w :double))
(defwl "cairo_move_to" cairo-move-to :void (cr :pointer) (x :double) (y :double))
(defwl "g_object_unref" g-object-unref :void (o :pointer))
(defwl "pango_cairo_create_layout" pango-cairo-create-layout :pointer (cr :pointer))
(defwl "pango_cairo_show_layout" pango-cairo-show-layout :void (cr :pointer) (layout :pointer))
(defwl "pango_font_description_from_string" pango-font-description-from-string :pointer (s :string))
(defwl "pango_font_description_free" pango-font-description-free :void (d :pointer))
(defwl "pango_layout_set_font_description" pango-layout-set-font-description :void (l :pointer) (d :pointer))
(defwl "pango_layout_set_text" pango-layout-set-text :void (l :pointer) (text :string) (len :int))
(defwl "pango_layout_set_markup" pango-layout-set-markup :void (l :pointer) (markup :string) (len :int))
(defwl "pango_layout_set_width" pango-layout-set-width :void (l :pointer) (w :int))
(defwl "pango_layout_set_ellipsize" pango-layout-set-ellipsize :void (l :pointer) (mode :int))
(defwl "pango_layout_set_wrap" pango-layout-set-wrap :void (l :pointer) (mode :int))
(defwl "pango_layout_set_height" pango-layout-set-height :void (l :pointer) (h :int))
(defwl "pango_layout_get_pixel_size" pango-layout-get-pixel-size :void (l :pointer) (w :pointer) (h :pointer))

(defwl "wlr_buffer_init" wlr-buffer-init :void (b :pointer) (impl :pointer) (w :int) (h :int))
(defwl "wlr_buffer_finish" wlr-buffer-finish :void (b :pointer))
(defwl "wlr_buffer_drop" wlr-buffer-drop :void (b :pointer))
(defwl "wlr_scene_buffer_create" wlr-scene-buffer-create :pointer (parent :pointer) (b :pointer))
(defwl "wlr_scene_buffer_set_buffer" wlr-scene-buffer-set-buffer :void (sb :pointer) (b :pointer))

(defconstant +cairo-format-argb32+ 0)
(defconstant +pango-scale+ 1024)
(defconstant +pango-ellipsize-end+ 3)
(defconstant +pango-wrap-word-char+ 2)
(defconstant +drm-format-argb8888+ #x34325241) ; Cairo の ARGB32 (premultiplied, ネイティブエンディアン) と同じ並び

;;; ---------------------------------------------------------------- 見た目の設定
(defvar *ui-font* "Sans 13" "clwwm 自身が描く画面のフォント (Pango の書式。例: \"Noto Sans CJK JP 13\")")
(defvar *ui-background-color* '(0.11 0.12 0.15 0.96))
(defvar *ui-text-color* '(0.86 0.88 0.92 1.0))
(defvar *ui-dim-color* '(0.55 0.58 0.65 1.0))
(defvar *ui-selection-color* '(0.36 0.56 0.96 0.35))
(defvar *ui-match-color* '(0.98 0.74 0.36 1.0) "絞り込みで一致した文字の色")
(defvar *ui-error-color* '(0.95 0.47 0.47 1.0) "エラーの色")

;;; ---------------------------------------------------------------- Cairo の画像 -> wlr_buffer
(defvar *ui-buffers* (make-hash-table) "wlr_buffer のアドレス -> その画素を持つ cairo surface")
(defvar *ui-buffer-impl* nil "struct wlr_buffer_impl (C のメモリ)")

(cffi:defcallback ui-buffer-destroy :void ((buf :pointer))
  (handler-case
      (let ((surface (gethash (cffi:pointer-address buf) *ui-buffers*)))
        (wlr-buffer-finish buf)
        (remhash (cffi:pointer-address buf) *ui-buffers*)
        (when surface (cairo-surface-destroy surface))
        (cffi:foreign-free buf))
    (serious-condition (e) (format *error-output* "~&clwwm: ui buffer destroy: ~a~%" e))))

(cffi:defcallback ui-buffer-begin-access :bool
    ((buf :pointer) (flags :uint32) (data :pointer) (format :pointer) (stride :pointer))
  (declare (ignore flags))
  (let ((surface (gethash (cffi:pointer-address buf) *ui-buffers*)))
    (cond ((null surface) nil)
          (t (setf (cffi:mem-ref data :pointer) (cairo-image-surface-get-data surface)
                   (cffi:mem-ref format :uint32) +drm-format-argb8888+
                   (cffi:mem-ref stride :size) (cairo-image-surface-get-stride surface))
             t))))

(cffi:defcallback ui-buffer-end-access :void ((buf :pointer))
  (declare (ignore buf)))

(defun ui-buffer-impl ()
  "wlr_buffer_impl を作る (reload のたびに関数ポインタを入れ直す。前のバッファも同じ表を指す)。"
  (unless *ui-buffer-impl*
    (setf *ui-buffer-impl* (cffi:foreign-alloc :pointer :count 5 :initial-element (cffi:null-pointer))))
  ;; 1 (get_dmabuf) と 2 (get_shm) は NULL のまま
  (setf (cffi:mem-aref *ui-buffer-impl* :pointer 0) (cffi:callback ui-buffer-destroy)
        (cffi:mem-aref *ui-buffer-impl* :pointer 3) (cffi:callback ui-buffer-begin-access)
        (cffi:mem-aref *ui-buffer-impl* :pointer 4) (cffi:callback ui-buffer-end-access))
  *ui-buffer-impl*)

(defun ui-render (width height draw-fn)
  "WIDTH x HEIGHT の画像に (DRAW-FN cairo) で描き、それを持つ wlr_buffer を返す。
返したバッファは scene に渡したあと wlr-buffer-drop する (scene が使い終われば ui-buffer-destroy で解放される)。"
  (let ((surface (cairo-image-surface-create +cairo-format-argb32+ width height)))
    (let ((cr (cairo-create surface)))
      (unwind-protect (funcall draw-fn cr)
        (cairo-destroy cr)))
    (cairo-surface-flush surface)
    (let ((buf (cffi:foreign-alloc :uint8 :count +sizeof-wlr-buffer+ :initial-element 0)))
      (setf (gethash (cffi:pointer-address buf) *ui-buffers*) surface)
      (wlr-buffer-init buf (ui-buffer-impl) width height)
      buf)))

;;; ---------------------------------------------------------------- 描画ヘルパ
(defun ui-set-color (cr color)
  (destructuring-bind (r g b &optional (a 1.0)) color
    (cairo-set-source-rgba cr (float r 1d0) (float g 1d0) (float b 1d0) (float a 1d0))))

(defun ui-rounded-rect (cr x y w h r)
  (let ((x (float x 1d0)) (y (float y 1d0)) (w (float w 1d0)) (h (float h 1d0)) (r (float r 1d0))
        (pi/2 (/ pi 2)))
    (cairo-new-sub-path cr)
    (cairo-arc cr (- (+ x w) r) (+ y r) r (- pi/2) 0d0)
    (cairo-arc cr (- (+ x w) r) (- (+ y h) r) r 0d0 pi/2)
    (cairo-arc cr (+ x r) (- (+ y h) r) r pi/2 pi)
    (cairo-arc cr (+ x r) (+ y r) r pi (* 3 pi/2))
    (cairo-close-path cr)))

(defun ui-fill-rect (cr x y w h color &key (radius 0))
  (ui-set-color cr color)
  (if (plusp radius)
      (ui-rounded-rect cr x y w h radius)
      (cairo-rectangle cr (float x 1d0) (float y 1d0) (float w 1d0) (float h 1d0)))
  (cairo-fill cr))

(defun one-line (text)
  "改行やタブを空白にする (1 行に描くため)。"
  (substitute-if #\Space (lambda (c) (member c '(#\Newline #\Return #\Tab))) (or text "")))

;; フォントの指定は毎回解釈せず、*ui-font* が変わったときだけ作り直す
(defvar *ui-font-cache* nil "(フォント文字列 PangoFontDescription* 行の高さ)")

(defun ui-font-entry ()
  (unless (equal (first *ui-font-cache*) *ui-font*)
    (when *ui-font-cache* (pango-font-description-free (second *ui-font-cache*)))
    (setf *ui-font-cache* (list *ui-font* (pango-font-description-from-string *ui-font*) nil)))
  *ui-font-cache*)

(defmacro with-ui-layout ((layout cr) &body body)
  `(let ((,layout (pango-cairo-create-layout ,cr)))
     (unwind-protect
          (progn (pango-layout-set-font-description ,layout (second (ui-font-entry)))
                 ,@body)
       (g-object-unref ,layout))))

(defun layout-pixel-size (layout)
  (cffi:with-foreign-objects ((w :int) (h :int))
    (pango-layout-get-pixel-size layout w h)
    (values (cffi:mem-ref w :int) (cffi:mem-ref h :int))))

(defvar *ui-scratch-cr* nil "描かずに文字の大きさを測るための cairo (1x1 の画像に描く)")

(defun ui-scratch-cr ()
  (or *ui-scratch-cr*
      (let ((surface (cairo-image-surface-create +cairo-format-argb32+ 1 1)))
        (prog1 (setf *ui-scratch-cr* (cairo-create surface))
          (cairo-surface-destroy surface))))) ; cairo が参照を持つ

(defun ui-text-size (text)
  "TEXT を 1 行で描いたときの (values 幅 高さ)。描く前に大きさを決めたいとき用。"
  (with-ui-layout (layout (ui-scratch-cr))
    (pango-layout-set-text layout (one-line text) -1)
    (layout-pixel-size layout)))

(defun ui-line-height ()
  "*ui-font* の 1 行の高さ (px)。フォントごとに一度だけ測る。"
  (let ((entry (ui-font-entry)))
    (or (third entry)
        (setf (third entry) (nth-value 1 (ui-text-size "Ag漢字"))))))

(defun color-hex (color)
  (destructuring-bind (r g b &rest a) color
    (declare (ignore a))
    (format nil "#~{~2,'0x~}" (mapcar (lambda (v) (round (* 255 (max 0 (min 1 v))))) (list r g b)))))

(defun write-markup-char (c out)
  (case c
    (#\& (write-string "&amp;" out))
    (#\< (write-string "&lt;" out))
    (#\> (write-string "&gt;" out))
    (t (write-char c out))))

(defun highlight-markup (text hits color)
  "TEXT のうち、位置 HITS の文字を COLOR の太字にした Pango markup。"
  (let ((open (format nil "<span foreground=\"~a\" weight=\"bold\">" (color-hex color))))
    (with-output-to-string (o)
      (loop for c across text for i from 0
            do (cond ((member i hits)
                      (write-string open o) (write-markup-char c o) (write-string "</span>" o))
                     (t (write-markup-char c o)))))))

(defun ui-text (cr text x y &key (color *ui-text-color*) width right hits)
  "TEXT を 1 行で描き、描いた幅を返す。Y が上端。X は左端 (RIGHT なら右端)。
WIDTH があれば、はみ出す分を … にする。HITS (文字の位置のリスト) の文字は *ui-match-color* で描く。"
  (with-ui-layout (layout cr)
    (if hits
        (pango-layout-set-markup layout (highlight-markup (one-line text) hits *ui-match-color*) -1)
        (pango-layout-set-text layout (one-line text) -1))
    (when width
      (pango-layout-set-width layout (* (max 1 (round width)) +pango-scale+))
      (pango-layout-set-ellipsize layout +pango-ellipsize-end+))
    (let ((w (layout-pixel-size layout)))
      (ui-set-color cr color)
      (cairo-move-to cr (float (if right (- x w) x) 1d0) (float y 1d0))
      (pango-cairo-show-layout cr layout)
      w)))

;; 複数行の文字 (評価の結果など)
(defun setup-block-layout (layout text width max-lines)
  "WIDTH で折り返し、MAX-LINES 行を超える分は … にする。"
  (pango-layout-set-text layout (or text "") -1)
  (pango-layout-set-width layout (* (max 1 (round width)) +pango-scale+))
  (pango-layout-set-wrap layout +pango-wrap-word-char+)
  (pango-layout-set-height layout (- max-lines))
  (pango-layout-set-ellipsize layout +pango-ellipsize-end+))

(defun ui-text-block-height (text width max-lines)
  "ui-text-block で描いたときの高さ。"
  (with-ui-layout (layout (ui-scratch-cr))
    (setup-block-layout layout text width max-lines)
    (nth-value 1 (layout-pixel-size layout))))

(defun ui-text-block (cr text x y width max-lines &key (color *ui-text-color*))
  "TEXT を (X, Y) を左上にして、幅 WIDTH で折り返して描く (最大 MAX-LINES 行)。描いた高さを返す。"
  (with-ui-layout (layout cr)
    (setup-block-layout layout text width max-lines)
    (ui-set-color cr color)
    (cairo-move-to cr (float x 1d0) (float y 1d0))
    (pango-cairo-show-layout cr layout)
    (nth-value 1 (layout-pixel-size layout))))

;;; ---------------------------------------------------------------- 表示する場所
(defvar *ui-tree* nil "clwwm 自身が描く画面の scene tree (overlay 層の上、ロック画面の下)")

(defun ensure-ui-tree ()
  (unless *ui-tree*
    (setf *ui-tree* (wlr-scene-tree-create *scene*)))
  *ui-tree*)

(defstruct (ui-panel (:conc-name panel-))
  "画面に出している 1 枚の画像。node = wlr_scene_buffer* (先頭が wlr_scene_node)。"
  node (x 0) (y 0) (w 0) (h 0))

(defun ui-panel-show (panel buffer x y w h)
  "PANEL の画像を BUFFER (ui-render の戻り値) に替えて (X, Y) に置く。BUFFER の参照は PANEL が引き取る。"
  (if (panel-node panel)
      (wlr-scene-buffer-set-buffer (panel-node panel) buffer)
      (setf (panel-node panel) (wlr-scene-buffer-create (ensure-ui-tree) buffer)))
  (wlr-buffer-drop buffer)
  (wlr-scene-node-set-position (panel-node panel) x y)
  (setf (panel-x panel) x (panel-y panel) y (panel-w panel) w (panel-h panel) h)
  panel)

(defun ui-panel-destroy (panel)
  (when (and panel (panel-node panel))
    (wlr-scene-node-destroy (panel-node panel))
    (setf (panel-node panel) nil)))

(defun ui-panel-contains-p (panel x y)
  (and panel (panel-node panel)
       (point-in-rect-p x y (panel-x panel) (panel-y panel) (panel-w panel) (panel-h panel))))

;;; ---------------------------------------------------------------- 画面の部品
(defstruct (ui-line (:conc-name line-))
  "入力中の文字列と、カーソルの位置 (文字の番号。0 なら先頭)。"
  (text "") (point 0))

(defun line-set (line text &optional (point (length text)))
  "LINE の中身を TEXT にする (カーソルは既定で末尾)。"
  (setf (line-text line) text (line-point line) point)
  line)

(defvar *ui-screen-margin* 80 "パネルの幅を、モニターの幅からこれだけ引いた幅までに抑える")

(defun ui-panel-width (preferred mw)
  "PREFERRED の幅を、モニターの幅 MW に収まるように縮める (300px より狭くはしない)。"
  (max 300 (min preferred (- mw *ui-screen-margin*))))

(defun ui-draw-frame (cr w h)
  "パネルの背景 (角丸) と枠 (フォーカス中のウィンドウの枠の色)。"
  (ui-fill-rect cr 0 0 w h *ui-background-color* :radius 10)
  (ui-set-color cr *border-color-focused*)
  (cairo-set-line-width cr 2d0)
  (ui-rounded-rect cr 1 1 (- w 2) (- h 2) 9)
  (cairo-stroke cr))

(defun ui-target-monitor () (or *selmon* (first *monitors*)))

(defun ui-panel-present (panel width height draw-fn &key (valign :upper))
  "WIDTH x HEIGHT の画像に枠を描いてから (DRAW-FN cairo) で描き、選択中のモニターの横方向の中央に出す。
VALIGN が :upper なら上から 1/5 の位置、:center なら縦も中央。"
  (let ((m (ui-target-monitor)))
    (when m
      (multiple-value-bind (mx my mw mh) (mon-box m)
        (ui-panel-show panel
                       (ui-render width height (lambda (cr) (ui-draw-frame cr width height) (funcall draw-fn cr)))
                       (+ mx (floor (- mw width) 2))
                       (+ my (if (eq valign :center) (max 0 (floor (- mh height) 2)) (floor mh 5)))
                       width height)))))

(defun visible-tail (text width)
  "TEXT が WIDTH に入りきらなければ、入りきるいちばん長い末尾を返す (入力中の場所が見えるように)。"
  (if (<= (ui-text-size text) width)
      text
      ;; 入りきる末尾の開始位置を二分探索する (lo は入りきらない、hi は入りきる)
      (let ((lo 0) (hi (length text)))
        (loop while (> (- hi lo) 1)
              do (let ((mid (floor (+ lo hi) 2)))
                   (if (<= (ui-text-size (subseq text mid)) width) (setf hi mid) (setf lo mid))))
        (subseq text hi))))

(defun ui-draw-input (cr label line x y width)
  "入力欄: 薄い色の LABEL、入力中の LINE (ui-line)、カーソル。
カーソルより前が入りきらなければ前を削り、後ろが入りきらなければ … にする。"
  (let* ((text (line-text line))
         (point (line-point line))
         (lw (ui-text cr label x y :color *ui-dim-color*))
         (room (- width lw 4))
         (bw (ui-text cr (visible-tail (subseq text 0 point) room) (+ x lw) y))
         (cx (+ x lw bw)))
    (when (< point (length text))
      (ui-text cr (subseq text point) (+ cx 1) y :width (max 1 (- room bw 1))))
    (ui-fill-rect cr cx y 2 (ui-line-height) *ui-text-color*)))

;;; ---------------------------------------------------------------- 入力を受け取る画面
;;; 一度に 1 つだけ。出している間は、キーとクリックはすべてそれが受け取る (input.lisp)。
;;; 画面ロックのときは閉じる (lock.lisp)。
(defstruct (ui-modal (:conc-name modal-))
  "NAME で見分ける。ON-KEY は (kb keycode mods)、ON-BUTTON は (x y) を受け取る。
ON-CLOSE は閉じるときの後片付け (なくてもよい)。PANEL は閉じるときに消す。
関数は名前 (シンボル) で渡す (reload で入れ替わるように)。"
  name on-key on-button on-close panel)

(defvar *ui-modal* nil "いま入力を受け取っている ui-modal")

(defun ui-modal-active-p () (and *ui-modal* t))

(defun ui-modal-is (name)
  "いま NAME の画面を出しているか。"
  (and *ui-modal* (eq (modal-name *ui-modal*) name)))

(defun ui-modal-close ()
  (let ((m *ui-modal*))
    (when m
      (setf *ui-modal* nil)
      (unwind-protect (when (modal-on-close m) (funcall (modal-on-close m)))
        (ui-panel-destroy (modal-panel m))))))

(defun ui-modal-open (modal)
  "MODAL に入力を渡し始める。ほかのものを出していれば、それは閉じる。"
  (ui-modal-close)
  (setf *ui-modal* modal))

(defun ui-modal-call (fn &rest args)
  "FN を呼ぶ。エラーになったら記録して画面を閉じる (コンポジタは止めない)。"
  (handler-case (apply fn args)
    (error (e)
      (log-line "clwwm: ~(~a~) failed: ~a" fn e)
      (ui-modal-close))))

(defun ui-modal-toggle (modal show-fn)
  "MODAL を出していれば閉じる。出していなければ (ロック中は除く) 出して、(SHOW-FN) で準備して描く。"
  (cond ((ui-modal-is (modal-name modal)) (ui-modal-close))
        ;; ロック中と、出す先のモニターがないとき (見えないのにキーを取ってしまう) は出さない
        ((or (locked-p) (null (ui-target-monitor))) nil)
        (t (ui-modal-open modal)
           (ui-modal-call show-fn))))

(defun ui-modal-handle-key (kb keycode mods)
  (ui-modal-call (modal-on-key *ui-modal*) kb keycode mods)
  t)

(defun ui-modal-handle-button (x y)
  (ui-modal-call (modal-on-button *ui-modal*) x y)
  t)

;;; ---------------------------------------------------------------- キー
(defmacro keysym (name)
  "keysym の名前 (\"Escape\" など) の番号。読み込んだときに一度だけ引く。"
  `(load-time-value (xkb-keysym-from-name ,name 0) t))

(defmacro key-is (sym &rest names)
  "SYM が NAMES (keysym の名前) のどれかか。"
  `(or ,@(mapcar (lambda (name) `(= ,sym (keysym ,name))) names)))

(defun modifier-keysym-p (sym)
  "Shift / Ctrl / Alt / Super などの修飾キーだけの keysym か。"
  (or (<= (keysym "Shift_L") sym (keysym "Hyper_R"))
      (= sym (keysym "ISO_Level3_Shift"))))

(defun ui-cancel-key-p (sym ctrl mods)
  "閉じるキーか: Mod を押しながらのキー (開いたキーをもう一度など)、Escape、Ctrl+g、Ctrl+[。"
  (or (logtest mods *mod*)
      (key-is sym "Escape")
      (and ctrl (key-is sym "g" "bracketleft"))))

;;; ---------------------------------------------------------------- 1 行の入力欄
(defun line-replace (line from to &optional (insert ""))
  "LINE の FROM から TO までを INSERT に置き換え、カーソルを入れた文字の後ろへ置く。
文字列が変わったら :edit、カーソルだけなら :move を返す。"
  (let* ((s (line-text line)) (n (length s))
         (from (max 0 (min n from))) (to (max from (min n to))))
    (cond ((and (= from to) (string= insert ""))
           (setf (line-point line) from)
           :move)
          (t (line-set line (concatenate 'string (subseq s 0 from) insert (subseq s to))
                       (+ from (length insert)))
             :edit))))

(defun line-insert (line text)
  "LINE のカーソルの位置に TEXT を入れる。"
  (line-replace line (line-point line) (line-point line) text))

(defun word-char-p (c) (alphanumericp c))

(defun backward-word-pos (s p)
  "P から前へ、語の先頭まで (Emacs の M-b)。"
  (loop while (and (> p 0) (not (word-char-p (char s (1- p))))) do (decf p))
  (loop while (and (> p 0) (word-char-p (char s (1- p)))) do (decf p))
  p)

(defun forward-word-pos (s p)
  "P から後ろへ、次の語の先頭まで (いまの語と、その後ろの区切りを越える)。"
  (let ((n (length s)))
    (loop while (and (< p n) (word-char-p (char s p))) do (incf p))
    (loop while (and (< p n) (not (word-char-p (char s p)))) do (incf p))
    p))

(defun backward-space-word-pos (s p)
  "P から前へ、空白で区切った語の先頭まで (シェルの Ctrl+w)。"
  (loop while (and (> p 0) (char= (char s (1- p)) #\Space)) do (decf p))
  (loop while (and (> p 0) (char/= (char s (1- p)) #\Space)) do (decf p))
  p)

(defun ui-line-edit (line sym mods text)
  "1 行の入力欄でのキー (Emacs / シェル風)。文字列を変えたら :edit、カーソルだけなら :move、
関係ないキーなら NIL を返す。TEXT はキーが打つ文字。
  ← → / Ctrl+b Ctrl+f      1 文字動く
  Ctrl+← / Alt+b  前の語の先頭へ       Ctrl+→ / Alt+f  次の語の先頭へ
  Home End / Ctrl+a Ctrl+e  先頭 / 末尾へ
  BackSpace / Delete Ctrl+d 前 / 後ろの 1 文字を消す
  Alt+BackSpace  前の語の先頭まで消す   Alt+d  次の語の先頭まで消す
  Ctrl+w  前の (空白で区切った) 1 語を消す      Ctrl+u / Ctrl+k  カーソルより前 / 後ろを全部消す"
  (let* ((s (line-text line)) (p (line-point line)) (n (length s))
         (ctrl (logtest mods +mod-ctrl+)) (alt (logtest mods +mod-alt+)))
    (flet ((move (np) (setf (line-point line) (max 0 (min n np))) :move)
           (edit (from to &optional (insert "")) (line-replace line from to insert)))
      (cond
        ((or (and (or ctrl alt) (key-is sym "Left")) (and alt (key-is sym "b"))) (move (backward-word-pos s p)))
        ((or (and (or ctrl alt) (key-is sym "Right")) (and alt (key-is sym "f"))) (move (forward-word-pos s p)))
        ((or (key-is sym "Left") (and ctrl (key-is sym "b"))) (move (1- p)))
        ((or (key-is sym "Right") (and ctrl (key-is sym "f"))) (move (1+ p)))
        ((or (key-is sym "Home") (and ctrl (key-is sym "a"))) (move 0))
        ((or (key-is sym "End") (and ctrl (key-is sym "e"))) (move n))
        ((and alt (key-is sym "BackSpace")) (edit (backward-word-pos s p) p))
        ((key-is sym "BackSpace") (edit (1- p) p))
        ((and alt (key-is sym "d")) (edit p (forward-word-pos s p)))
        ((or (key-is sym "Delete") (and ctrl (key-is sym "d"))) (edit p (1+ p)))
        ((and ctrl (key-is sym "w")) (edit (backward-space-word-pos s p) p))
        ((and ctrl (key-is sym "u")) (edit 0 p))
        ((and ctrl (key-is sym "k")) (edit p n))
        ((or ctrl alt) nil)
        (t (let ((text (remove-if-not (lambda (c) (or (graphic-char-p c) (char= c #\Space))) text)))
             (and (plusp (length text)) (edit p p text))))))))

;;; ---------------------------------------------------------------- クリップボード
;;; wl-clipboard (wl-copy / wl-paste) に任せる。どちらもこのコンポジタのクライアントなので、
;;; 終わるのを待つとコンポジタが止まる。wl-copy は起動するだけ、wl-paste はタイマーで終わりを見に行く。
;;; 中身の受け渡しは XDG_RUNTIME_DIR (メモリ上) のファイルで行い、すぐに消す。
(defun clipboard-file (name)
  "受け渡しのファイル。XDG_RUNTIME_DIR (本人だけが読み書きできる) がなければ使わない (/tmp には置かない)。"
  (let ((dir (uiop:getenv "XDG_RUNTIME_DIR")))
    (unless (and dir (plusp (length dir)))
      (error "XDG_RUNTIME_DIR がないので、クリップボードは使えません"))
    (format nil "~a/clwwm-~a" dir name)))

(defmacro clipboard-op (what &body body)
  "BODY がエラーになったら (wl-clipboard がないなど) 記録して NIL を返す (画面は閉じない)。"
  `(handler-case (progn ,@body)
     (error (e) (log-line "clwwm: ~a: ~a" ,what e) nil)))

(defun ui-copy (text)
  "TEXT をクリップボードに入れる。できたら T。"
  (clipboard-op "copy"
    (let ((file (clipboard-file "copy")))
      (with-open-file (o file :direction :output :if-exists :supersede :external-format :utf-8)
        (write-string text o))
      ;; wl-copy はファイルを開いた状態で起動するので、すぐ消してよい
      (unwind-protect (spawn '("wl-copy") :input file)
        (ignore-errors (delete-file file)))
      t)))

(defvar *ui-paste* nil "読み込み中の貼り付け: (process on-text modal 始めた時刻)")
(defvar *ui-paste-timer* nil)
(defvar *ui-paste-timeout* 2 "wl-paste をこれ (秒) より長くは待たない")

(defun ui-paste-finish (&key kill)
  "読み込み中の貼り付けを片付ける。KILL なら wl-paste を止める。読んだ文字列 (読めなければ NIL) を返す。"
  (let ((proc (first *ui-paste*)) (file (clipboard-file "paste")))
    (setf *ui-paste* nil)
    (when kill
      ;; 止めて、終わるのを待つ (待たないとゾンビが残る)
      (ignore-errors (sb-ext:process-kill proc 9) (sb-ext:process-wait proc)))
    (unwind-protect
         (and (not kill) (eql (sb-ext:process-exit-code proc) 0)
              ;; UTF-8 でないものは ? にする
              (uiop:read-file-string file :external-format '(:utf-8 :replacement #\?)))
      (sb-ext:process-close proc)
      (ignore-errors (delete-file file)))))

(cffi:defcallback ui-paste-tick :int ((data :pointer))
  (declare (ignore data))
  (handler-case
      (destructuring-bind (proc on-text modal start) *ui-paste*
        (cond
          ((not (sb-ext:process-alive-p proc))
           (let ((text (ui-paste-finish)))
             ;; 貼り付けを頼んだ画面がまだ出ていれば渡す
             (when (and text (eq *ui-modal* modal))
               (ui-modal-call on-text text))))
          ((> (- (get-internal-real-time) start) (* *ui-paste-timeout* internal-time-units-per-second))
           (ui-paste-finish :kill t))
          (t (ui-paste-arm))))
    (error (e)
      (setf *ui-paste* nil)
      (log-line "clwwm: paste: ~a" e)))
  0)

(defun ui-paste-arm ()
  (unless *ui-paste-timer*
    (setf *ui-paste-timer* (wl-event-loop-add-timer (wl-display-get-event-loop *display*)
                                                    (cffi:callback ui-paste-tick) (cffi:null-pointer))))
  (wl-event-source-timer-update *ui-paste-timer* 20))

(defun ui-paste (on-text)
  "クリップボードの文字を読み、読めたら (ON-TEXT 文字列) を呼ぶ。"
  (when *ui-paste* (ui-paste-finish :kill t))
  (clipboard-op "paste"
    (setf *ui-paste* (list (spawn '("wl-paste" "--no-newline" "--type" "text") :output (clipboard-file "paste"))
                           on-text *ui-modal* (get-internal-real-time)))
    (ui-paste-arm)))

(defun ui-paste-key-p (sym mods)
  "貼り付けのキーか: Ctrl+y、Ctrl+v、Shift+Insert。"
  (or (and (logtest mods +mod-ctrl+) (key-is sym "y" "v"))
      (and (logtest mods +mod-shift+) (key-is sym "Insert"))))

(defun ui-line-paste (line on-change)
  "クリップボードの文字を (1 行にして) LINE のカーソルの位置に入れ、(ON-CHANGE) を呼ぶ。"
  (ui-paste (lambda (text)
              (when (plusp (length text))
                (line-insert line (one-line text))
                (funcall on-change)))))
