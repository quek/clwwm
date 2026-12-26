;;;; 猫: マウスカーソルを追いかけて走り、追いつくと顔を洗って寝る (oneko と同じ動き)
;;;;
;;;; X11 の oneko は xwayland-satellite の上では動けない (Wayland のウィンドウは自分の位置を動かせず、
;;;; X のクライアントには Wayland のウィンドウの上にいるカーソルの位置が見えない) ので、clwwm 自身が描く。
;;;; (toggle-neko) で出し入れする。寝ている間はタイマーを止め、カーソルが動いたら起きる。
(in-package #:clwwm)

;; ffi.lisp は reload されないので、ここで宣言する
(defwl "wlr_scene_node_lower_to_bottom" wlr-scene-node-lower-to-bottom :void (n :pointer))

(defvar *neko-speed* 13 "1 回 (*neko-interval*) に走る距離 (px)")
(defvar *neko-interval* 125 "動きの間隔 (ミリ秒)")
(defvar *neko-idle* 6 "止まっている猫は、カーソルが縦か横にこれより多く (px) 動くまで気づかない")
(defvar *neko-scale* 1 "絵の拡大率 (整数。1 なら 32x32 px)")
(defvar *neko-line-color* '(0.0 0.0 0.0 1.0) "線の色")
(defvar *neko-fur-color* '(1.0 1.0 1.0 1.0) "毛の色")

(defconstant +neko-sprite-size+ 32)

(defparameter *neko-frames*
  '((:stop :mati2) (:jare :jare2 :mati2) (:kaki :kaki1 :kaki2) (:akubi :mati3) (:sleep :sleep1) (:awake :awake)
    (:u-move :up1 :up2) (:d-move :down1 :down2) (:l-move :left1 :left2) (:r-move :right1 :right2)
    (:ul-move :upleft1 :upleft2) (:ur-move :upright1 :upright2)
    (:dl-move :dwleft1 :dwleft2) (:dr-move :dwright1 :dwright2)
    (:u-togi :utogi1 :utogi2) (:l-togi :ltogi1 :ltogi2) (:r-togi :rtogi1 :rtogi2))
  "状態 -> 交互に見せる絵。:stop 立ち止まる、:jare 顔を洗う、:kaki 頭を掻く、:akubi あくび、:sleep 寝る、
:awake 気づく、:*-move 走る、:*-togi 画面の端で爪を研ぐ。")

(defparameter *neko-rests*
  '((:stop 8 :jare) (:jare 20 :kaki) (:kaki 8 :akubi) (:akubi 12 :sleep)
    (:u-togi 20 :kaki) (:l-togi 20 :kaki) (:r-togi 20 :kaki))
  "止まっているときの (状態 続ける回数 次の状態)。")

(defconstant +neko-awake-ticks+ 6)

(defstruct (neko (:conc-name neko-))
  "画面にいる猫。X, Y は絵の左上 (レイアウト座標。まだ置いていなければ NIL)。TICKS は今の状態になってからの回数、
ANCHOR は立ち止まったときのカーソルの位置 (x . y)、DRAWN は今出ている (絵 x y 大きさ)。"
  (panel (make-ui-panel)) x y (state :stop) (ticks 0) (anchor '(0 . 0)) drawn)

(defvar *neko* nil "画面にいる猫 (いなければ NIL)")
(defvar *neko-timer* nil)

(defun neko-size () (* +neko-sprite-size+ (max 1 (round *neko-scale*))))

;;; ---------------------------------------------------------------- 描画
;; 猫はカーソルのすぐそばにいるので、クリックは下のウィンドウへ通す
(cffi:defcallback neko-accepts-input :bool ((buffer :pointer) (sx :pointer) (sy :pointer))
  (declare (ignore buffer sx sy))
  nil)

(defun neko-paint (cr sprite)
  (let ((k (/ (neko-size) +neko-sprite-size+)))
    (loop for row in (rest (assoc sprite *neko-sprites*))
          for y from 0
          do (loop for x = 0 then end
                   while (< x (length row))
                   for c = (char row x)
                   ;; 同じ色の続きは 1 つの矩形にする
                   for end = (or (position c row :start x :test #'char/=) (length row))
                   unless (char= c #\Space)
                     do (ui-fill-rect cr (* k x) (* k y) (* k (- end x)) k
                                      (if (char= c #\#) *neko-line-color* *neko-fur-color*))))))

(defun neko-draw (n)
  "猫の今の絵を今の位置に出す (前と同じなら何もしない)。"
  (let* ((frames (rest (assoc (neko-state n) *neko-frames*)))
         (sprite (nth (mod (neko-ticks n) (length frames)) frames))
         (size (neko-size))
         (drawn (list sprite (neko-x n) (neko-y n) size))
         (panel (neko-panel n)))
    (unless (equal drawn (neko-drawn n))
      (let ((new (null (panel-node panel))))
        (ui-panel-show panel (ui-render size size (lambda (cr) (neko-paint cr sprite)))
                       (neko-x n) (neko-y n) size size)
        (when new
          (setf (cffi:mem-ref (panel-node panel) :pointer +off-scene-buffer-accepts-input+)
                (cffi:callback neko-accepts-input))
          ;; clwwm のほかの画面 (ウィンドウ選択など) よりは下
          (wlr-scene-node-lower-to-bottom (panel-node panel))))
      (setf (neko-drawn n) drawn))))

;;; ---------------------------------------------------------------- 動き
(defun neko-set-state (n state)
  (unless (eq state (neko-state n))
    (setf (neko-state n) state (neko-ticks n) 0)))

(defun neko-noticed-p (n cx cy)
  "立ち止まってから、カーソルが十分動いたか。"
  (destructuring-bind (ax . ay) (neko-anchor n)
    (or (> (abs (- cx ax)) *neko-idle*) (> (abs (- cy ay)) *neko-idle*))))

(defun neko-goal (cx cy box)
  "カーソル (CX CY) に足元が来る位置を、モニター BOX (x y w h) に収めたもの。
(values x y 壁)。壁は、カーソルに届かず突き当たった端での爪研ぎの状態 (なければ NIL)。"
  (destructuring-bind (mx my mw mh) box
    (let* ((size (neko-size))
           (x (- cx (floor size 2))) (y (- cy size))
           (right (- (+ mx mw) size)) (bottom (- (+ my mh) size)))
      (values (max mx (min x right)) (max my (min y bottom))
              (cond ((< x mx) :l-togi) ((> x right) :r-togi) ((< y my) :u-togi))))))

(defun neko-direction (dx dy)
  "(DX DY) へ走るときの状態 (8 方向)。"
  (aref #(:r-move :dr-move :d-move :dl-move :l-move :ul-move :u-move :ur-move)
        (mod (round (atan dy dx) (/ pi 4)) 8)))

(defun neko-run (n gx gy)
  "目的地 (GX GY) へ 1 歩走る。着いていれば止まる。"
  (let* ((dx (- gx (neko-x n))) (dy (- gy (neko-y n)))
         (distance (sqrt (+ (* dx dx) (* dy dy)))))
    (cond ((zerop distance) (neko-set-state n :stop))
          (t (let ((step (min 1 (/ (max 1 *neko-speed*) distance))))
               (neko-set-state n (neko-direction dx dy))
               (incf (neko-x n) (round (* step dx)))
               (incf (neko-y n) (round (* step dy))))))))

(defun neko-think (n cx cy box)
  "1 回分、猫の状態と位置を進める。"
  (multiple-value-bind (gx gy wall) (neko-goal cx cy box)
    (incf (neko-ticks n))
    (let ((rest (assoc (neko-state n) *neko-rests*)))
      (cond ((or rest (eq (neko-state n) :sleep))
             (cond ((neko-noticed-p n cx cy) (neko-set-state n :awake))
                   ((and rest (>= (neko-ticks n) (second rest)))
                    (neko-set-state n (or (and (eq (neko-state n) :stop) wall) (third rest))))))
            ((eq (neko-state n) :awake)
             (when (>= (neko-ticks n) +neko-awake-ticks+) (neko-run n gx gy)))
            (t (neko-run n gx gy)))
      (when (and (eq (neko-state n) :stop) (zerop (neko-ticks n)))
        (setf (neko-anchor n) (cons cx cy))))))

;;; ---------------------------------------------------------------- タイマー
(defun neko-cursor ()
  (multiple-value-bind (cx cy) (cursor-pos) (values (floor cx) (floor cy))))

(defun neko-arm () (wl-event-source-timer-update *neko-timer* (max 10 (round *neko-interval*))))

(defmacro with-neko-errors-handled (&body body)
  "BODY のエラーは記録して猫をしまう (C のフレームを抜けたり、ポインタの処理を止めたりしないように)。"
  `(handler-case (progn ,@body)
     (serious-condition (e)
       (format *error-output* "~&clwwm: neko: ~a~%" e)
       (ignore-errors (hide-neko)))))

(defun neko-wake ()
  "寝ている間、カーソルが動くたびに呼ばれる (*cursor-moved-hook*)。気づいたら起きて、タイマーを動かす。"
  (with-neko-errors-handled
    (when (and *neko* (multiple-value-call #'neko-noticed-p *neko* (neko-cursor)))
      (setf *cursor-moved-hook* nil)
      (neko-arm))))

(defun neko-tick ()
  (let ((n *neko*))
    (when n
      (multiple-value-bind (cx cy) (neko-cursor)
        (let ((m (monitor-at cx cy)))
          (when m                       ; サスペンド中などでモニターがなければ、戻るまで待つ
            (let ((box (multiple-value-list (mon-box m))))
              (unless (neko-x n)        ; 最初はモニターの中央から
                (destructuring-bind (mx my mw mh) box
                  (setf (neko-x n) (+ mx (floor (- mw (neko-size)) 2))
                        (neko-y n) (+ my (floor (- mh (neko-size)) 2))
                        (neko-state n) :awake)))
              (neko-think n cx cy box))
            (neko-draw n))))
      (if (eq (neko-state n) :sleep)
          (setf *cursor-moved-hook* 'neko-wake)
          (neko-arm)))))

(cffi:defcallback neko-tick-callback :int ((data :pointer))
  (declare (ignore data))
  (with-neko-errors-handled (neko-tick))
  0)

;;; ---------------------------------------------------------------- 出し入れ
(defun show-neko ()
  "猫を出す。起動時から出すなら init.lisp に (push 'show-neko *startup-hooks*)。"
  (cond ((null *display*)
         (log-line "neko: not started yet; use (push 'show-neko *startup-hooks*)"))
        ((null *neko*)
         (unless *neko-timer*
           (setf *neko-timer* (wl-event-loop-add-timer (wl-display-get-event-loop *display*)
                                                       (cffi:callback neko-tick-callback)
                                                       (cffi:null-pointer))))
         (setf *neko* (make-neko))
         (neko-arm)))
  (and *neko* t))

(defun hide-neko ()
  "猫をしまう。"
  (when *neko*
    (let ((n *neko*))
      (setf *neko* nil *cursor-moved-hook* nil)
      (wl-event-source-timer-update *neko-timer* 0)
      (ui-panel-destroy (neko-panel n))))
  nil)

(defun toggle-neko ()
  "猫を出す / しまう。出したら T を返す。"
  (if *neko* (hide-neko) (show-neko)))
