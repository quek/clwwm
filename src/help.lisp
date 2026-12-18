;;;; Mod+Shift+/ のショートカット一覧
;;;;
;;;; 既定 (*popup-style* :overlay) では、clwwm 自身が一覧を描く (ui.lisp)。
;;;; 1 列に収まらなければ段を増やし、スクロールせずに全部を見せる。何かキーを押すか、クリックで閉じる。
;;;; :terminal なら以前の版 (show-help-terminal: ghostty に一覧を出す)。
(in-package #:clwwm)

(defvar *help-max-rows* 20 "1 段に並べる行の数の上限 (これを超えたら段を増やす)")

(defvar *help-panel* (make-ui-panel))

(defconstant +help-pad+ 20)
(defconstant +help-col-gap+ 36)
(defconstant +help-key-gap+ 16)

(defun help-layout (entries mw mh)
  "ENTRIES を mw x mh のモニターに収める段組み。
(values 段数 1 段の行数 キー欄の幅 説明欄の幅 行の高さ 見出しの高さ)。説明欄が入りきらなければ縮める (… で切る)。"
  (let* ((n (max 1 (length entries)))
         (row-h (+ (ui-line-height) 6))
         (head-h (+ row-h 14))
         ;; 上下に 20px ずつ空け、余白と見出しを除いた高さに入る行数
         (rows-fit (max 1 (floor (- mh 40 (* 2 +help-pad+) head-h) row-h)))
         (cols (max (ceiling n rows-fit) (ceiling n *help-max-rows*)))
         (rows (ceiling n cols))
         (key-w (loop for e in entries maximize (ui-text-size (car e))))
         (doc-w (loop for e in entries maximize (ui-text-size (cdr e))))
         (room (- (floor (- mw *ui-screen-margin* (* 2 +help-pad+) (* (1- cols) +help-col-gap+)) cols)
                  key-w +help-key-gap+)))
    (values cols rows key-w (max 80 (min doc-w room)) row-h head-h)))

(defun help-render ()
  "一覧を描いて、選択中のモニターの中央に出す。"
  (let ((m (ui-target-monitor))
        (entries (help-entries)))
    (when m
      (multiple-value-bind (cols rows key-w doc-w row-h head-h)
          (multiple-value-bind (mx my mw mh) (mon-box m)
            (declare (ignore mx my))
            (help-layout entries mw mh))
        (let* ((pad +help-pad+)
               (col-w (+ key-w +help-key-gap+ doc-w))
               (width (+ (* 2 pad) (* cols col-w) (* (1- cols) +help-col-gap+))))
          (ui-panel-present
           *help-panel* width (+ pad head-h (* rows row-h) pad)
           (lambda (cr)
             ;; 見出しと、閉じ方 (右端)
             (ui-text cr (format nil "clwwm ショートカット  (Mod = ~a)" (mod-name)) pad pad)
             (ui-text cr "何かキーを押すと閉じる" (- width pad) pad :right t :color *ui-dim-color*)
             (ui-fill-rect cr pad (+ pad row-h 4) (- width (* 2 pad)) 1 *ui-dim-color*)
             ;; 上から下へ、段が埋まったら右の段へ
             (loop for (label . doc) in entries
                   for i from 0
                   for x = (+ pad (* (floor i rows) (+ col-w +help-col-gap+)))
                   for y = (+ pad head-h (* (mod i rows) row-h))
                   do (ui-text cr label x y :color *ui-match-color*)
                      (ui-text cr doc (+ x key-w +help-key-gap+) y :width doc-w)))
           :valign :center))))))

(defun help-handle-key (kb keycode mods)
  "修飾キー以外のキーで閉じる (Mod+Shift+/ をもう一度押しても閉じる)。"
  (declare (ignore mods))
  (unless (modifier-keysym-p (key-sym kb keycode))
    (ui-modal-close)))

(defun help-handle-button (x y)
  (declare (ignore x y))
  (ui-modal-close))

(defun show-help ()
  "ショートカット一覧を出す。すでに出していれば閉じる。"
  (if (eq *popup-style* :terminal)
      (show-help-terminal)
      (ui-modal-toggle (make-ui-modal :name 'help :on-key 'help-handle-key :on-button 'help-handle-button
                                      :panel *help-panel*)
                       'help-render)))
