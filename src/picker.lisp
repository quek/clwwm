;;;; Mod+l でウィンドウの一覧を出して、フォーカスするものを選ぶ
;;;;
;;;; 既定 (*popup-style* :overlay) では、clwwm 自身が一覧を描く (ui.lisp)。
;;;; 文字を打つと絞り込み、上下 / Tab で選んで Enter、Esc でやめる。
;;;;
;;;; :terminal なら以前の版: eval.lisp と同じ仕組みで、小さな浮動ターミナルに一覧を出し、入力した番号か文字を
;;;; (pick-window "...") という式として評価ファイル (req) に書く。コンポジタがそれを評価する。
(in-package #:clwwm)

(defvar *picker-app-id* "clwwm.pick")
(defvar *picker-command*
  "ghostty --gtk-single-instance=false --class=clwwm.pick --title=windows --window-width=90 --window-height=20 -e sh ~a"
  "ウィンドウ選択用ターミナルを開くコマンド。~a がスクリプトのファイル名になる。")

(defvar *picker-windows* '() "いま一覧に出しているウィンドウ (番号 = 位置 + 1)")

(defparameter *picker-script* "D=~a
cat \"$D/windows\"
printf '番号か文字 (空のまま Enter でやめる): '
IFS= read -r line || exit 0
[ -n \"$line\" ] || exit 0
esc=$(printf '%s' \"$line\" | sed 's/\\\\/\\\\\\\\/g; s/\"/\\\\\"/g')
rm -f \"$D/res\"
printf '(pick-window \"%s\")' \"$esc\" > \"$D/req.tmp\" && mv \"$D/req.tmp\" \"$D/req\"
i=0
while [ ! -e \"$D/res\" ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i+1)); done
rm -f \"$D/res\"
")

(defun picker-candidates ()
  "一覧に出すウィンドウ: 直近に使った順。全モニター。"
  (append (remove-if-not (lambda (w) (member w *windows*)) *mru*)
          (remove-if (lambda (w) (member w *mru*)) *windows*)))

(defun picker-line (i w)
  (format nil "~2d  ~a  ~a  [~a~:[~; 浮動~]]"
          (1+ i) (or (win-app-id w) "?") (or (win-title w) "")
          (or (win-mon w) "?") (win-floating w)))

(defvar *picker-pull* nil "T なら、選んだウィンドウをフォーカス中のフレームへ持ってくる")

(defun pick-window (query)
  "QUERY が番号ならその番号の、文字なら app-id かタイトルに含む最初のウィンドウへフォーカスする。"
  (let* ((n (ignore-errors (parse-integer query)))
         (w (if n
                (nth (1- n) *picker-windows*)
                (find-if (lambda (w)
                           (and (member w *windows*)
                                (or (search query (or (win-app-id w) "") :test #'char-equal)
                                    (search query (or (win-title w) "") :test #'char-equal))))
                         *picker-windows*))))
    (cond ((and w (member w *windows*))
           (if *picker-pull* (pull-window w) (focus-and-show w))
           (format nil "~a" (win-app-id w)))
          (t "見つかりません"))))

(defun show-window-picker-terminal (&key pull)
  "ウィンドウの一覧 (浮動ターミナル) を開く。すでに開いていれば閉じる。
*popup-style* が :terminal のときに使う、ghostty による以前の版。"
  (unless (find-window-by-app-id *picker-app-id*)
    (setf *picker-windows* (picker-candidates)
          *picker-pull* pull)
    (ensure-directories-exist (eval-dir))
    (with-open-file (out (concatenate 'string (eval-dir) "windows")
                         :direction :output :if-exists :supersede :external-format :utf-8)
      (loop for w in *picker-windows* for i from 0 do (write-line (picker-line i w) out)))
    (start-eval-polling))
  (toggle-popup-terminal *picker-app-id* *picker-command* "clwwm-eval/pick.sh"
                         (lambda (out) (format out *picker-script* (eval-dir)))))

;;; ---------------------------------------------------------------- clwwm 自身が描く版 (:overlay)
(defvar *picker-max-rows* 12 "一度に見せる候補の数 (それより多ければスクロールする)")
(defvar *picker-width* 900 "一覧の幅 (px)。モニターが狭ければ縮める")

(defstruct (picker-item (:conc-name item-))
  "候補 1 つ。文字列は開いたときに取っておく (ウィンドウが消えたあとに wlroots の構造体を読まないため)。
NAME は一覧に出す名前 (app-id を短くしたもの)。"
  win name title mon floating)

(defstruct (pk-match (:conc-name pm-))
  "絞り込んだ結果の 1 行。NAME-HITS / TITLE-HITS は一致した文字の位置 (色を変えて描く)。SCORE が小さいほど上。"
  item name-hits title-hits score)

(defun app-display-name (app-id)
  "一覧に出す名前: com.mitchellh.ghostty のような逆ドメイン形式なら最後の部分 (ghostty)。それ以外はそのまま。"
  (let* ((id (or app-id ""))
         (dot (position #\. id :from-end t)))
    (if (and dot (< (1+ dot) (length id)))
        (subseq id (1+ dot))
        id)))

(defun fuzzy-match (pattern text)
  "PATTERN の文字が TEXT にこの順に (間に別の文字があってもよく、大文字小文字は区別せずに) 現れれば、
一致した位置のリストと、一致の広がり (最初から最後までの文字数) を返す。いちばん狭く一致するところを選ぶ。"
  (let ((best nil) (best-span nil) (m (length pattern)) (n (length text)))
    (when (plusp m)
      (loop for start from 0 below n
            when (char-equal (char text start) (char pattern 0))
              do (let ((hits (list start)) (j 1) (i (1+ start)))
                   (loop while (and (< j m) (< i n))
                         do (when (char-equal (char text i) (char pattern j))
                              (push i hits) (incf j))
                            (incf i))
                   (when (= j m)
                     (let ((span (1+ (- (first hits) start))))
                       (when (or (null best-span) (< span best-span))
                         (setf best (nreverse hits) best-span span)))))))
    (values best best-span)))

(defvar *pk-items* '() "開いたときの候補 (直近に使った順)")
(defvar *pk-line* (make-ui-line) "入力欄 (絞り込む文字列)")
(defvar *pk-matches* #() "*pk-line* の文字列で絞り込んだ候補 (vector)")
(defvar *pk-selected* 0 "*pk-matches* の中で選んでいる位置")
(defvar *pk-top* 0 "見えている先頭の位置 (スクロール)")
(defvar *pk-panel* (make-ui-panel))

(defun pk-match-item (item terms)
  "ITEM が語 TERMS の全部に一致すれば pk-match を返す。語ごとに、名前とタイトルのうち狭く一致するほうを使う。"
  (let ((name (or (item-name item) "")) (title (or (item-title item) ""))
        (name-hits '()) (title-hits '()) (score 0))
    (dolist (term terms (make-pk-match :item item :name-hits name-hits :title-hits title-hits :score score))
      (multiple-value-bind (nh nspan) (fuzzy-match term name)
        (multiple-value-bind (th tspan) (fuzzy-match term title)
          (cond ((and nh (or (null th) (<= nspan tspan)))
                 ;; 名前での一致を少し優先し、前のほうで一致するものを上にする
                 (setf name-hits (union name-hits nh))
                 (incf score (+ (* 10 nspan) (first nh))))
                (th
                 (setf title-hits (union title-hits th))
                 (incf score (+ (* 10 tspan) (first th) 5)))
                (t (return nil))))))))

(defun pk-filter ()
  "入力した文字列で候補を絞り込む。空白で区切った語ごとに、その文字がこの順に名前かタイトルに現れるものだけを残す
(vv で vivaldi、sty で ghostty)。よく一致するものほど上、同じなら直近に使った順。"
  (let* ((terms (remove "" (uiop:split-string (line-text *pk-line*) :separator " ") :test #'string=))
         (matches (loop for item in *pk-items*
                        for m = (and (member (item-win item) *windows*) (pk-match-item item terms))
                        when m collect m)))
    (setf *pk-matches* (coerce (if terms (stable-sort matches #'< :key #'pm-score) matches) 'vector))))

(defun pk-clamp-selection ()
  (let ((n (length *pk-matches*)))
    (setf *pk-selected* (if (zerop n) 0 (mod *pk-selected* n)))
    ;; 選んでいる行が見えるようにスクロールする
    (cond ((< *pk-selected* *pk-top*) (setf *pk-top* *pk-selected*))
          ((>= *pk-selected* (+ *pk-top* *picker-max-rows*))
           (setf *pk-top* (1+ (- *pk-selected* *picker-max-rows*)))))
    (setf *pk-top* (max 0 (min *pk-top* (- n *picker-max-rows*))))))

;;; 一覧の寸法 (panel の中の座標)
(defconstant +pk-pad+ 14)
(defun pk-row-h () (+ (ui-line-height) 8))
(defun pk-rows-y0 () (+ +pk-pad+ (pk-row-h) 8))

(defun pk-draw-header (cr width)
  "入力欄 (右端に件数) と区切り線。"
  (let ((pad +pk-pad+)
        (count (format nil "~d / ~d" (length *pk-matches*) (length *pk-items*))))
    (ui-draw-input cr (if *picker-pull* "持ってくる: " "ウィンドウ: ") *pk-line* pad (+ pad 4)
                   (- width (* 2 pad) (ui-text-size count) 16))
    (ui-text cr count (- width pad) (+ pad 4) :right t :color *ui-dim-color*)
    (ui-fill-rect cr pad (+ pad (pk-row-h) 3) (- width (* 2 pad)) 1 *ui-dim-color*)))

(defun pk-draw-row (cr match ry width selected)
  "候補 1 行: 名前 (幅の 1/4)、タイトル、右端にモニター名と「浮動」。"
  (let* ((pad +pk-pad+) (item (pm-item match)) (ty (+ ry 4))
         (name-w (floor (- width (* 2 pad)) 4))
         (tail (format nil "~@[~a~]~:[~;  浮動~]"
                       (and (> (length *monitors*) 1) (item-mon item)) (item-floating item)))
         (tail-w (progn
                   (when selected      ; 文字より先にハイライトを塗る
                     (ui-fill-rect cr (- pad 6) ry (- width (* 2 (- pad 6))) (pk-row-h) *ui-selection-color* :radius 6))
                   (if (string= tail "") 0 (ui-text cr tail (- width pad) ty :right t :color *ui-dim-color*)))))
    (ui-text cr (or (item-name item) "?") pad ty
             :color *ui-dim-color* :width (- name-w 12) :hits (pm-name-hits match))
    (ui-text cr (or (item-title item) "") (+ pad name-w) ty
             :width (- width (* 2 pad) name-w tail-w 16) :hits (pm-title-hits match))))

(defun pk-render ()
  "一覧を描き直して画面に出す。"
  (let* ((n (length *pk-matches*))
         (m (ui-target-monitor))
         (width (ui-panel-width *picker-width* (if m (nth-value 2 (mon-box m)) 0)))
         (height (+ (pk-rows-y0) (* (max 1 (min n *picker-max-rows*)) (pk-row-h)) +pk-pad+)))
    (ui-panel-present
     *pk-panel* width height
     (lambda (cr)
       (pk-draw-header cr width)
       (if (zerop n)
           (ui-text cr "(該当なし)" +pk-pad+ (+ (pk-rows-y0) 4) :color *ui-dim-color*)
           (loop for i from *pk-top* below (min n (+ *pk-top* *picker-max-rows*))
                 for ry from (pk-rows-y0) by (pk-row-h)
                 do (pk-draw-row cr (aref *pk-matches* i) ry width (= i *pk-selected*))))))))

(defun pk-teardown ()
  "閉じるときの後片付け。"
  (setf *pk-items* '() *pk-matches* #())
  (line-set *pk-line* ""))

(defun picker-choose (index)
  "候補 INDEX のウィンドウを選んで閉じる。"
  (let ((item (and (< -1 index (length *pk-matches*)) (pm-item (aref *pk-matches* index))))
        (pull *picker-pull*))
    (ui-modal-close)
    (when (and item (member (item-win item) *windows*))
      (if pull (pull-window (item-win item)) (focus-and-show (item-win item))))))

(defun picker-update (&key (selected *pk-selected*) refilter)
  "選択を SELECTED にして描き直す。REFILTER なら絞り込み直して先頭を選ぶ。"
  (setf *pk-selected* selected)
  (when refilter (pk-filter) (setf *pk-selected* 0 *pk-top* 0))
  (pk-clamp-selection)
  (pk-render))

(defun pk-start ()
  "一覧を作って出す。先頭は今フォーカスしているウィンドウなので、2 番目 (直前に使ったもの) を選んでおく。"
  (setf *pk-top* 0
        *pk-items* (mapcar (lambda (w)
                             (make-picker-item :win w :name (app-display-name (win-app-id w))
                                               :title (win-title w)
                                               :mon (win-mon w) :floating (win-floating w)))
                           (picker-candidates)))
  (pk-filter)
  (setf *pk-selected* (if (and *focused* (> (length *pk-matches*) 1)
                               (eq (item-win (pm-item (aref *pk-matches* 0))) *focused*))
                          1 0))
  (pk-clamp-selection)
  (pk-render))

(defun show-window-picker-overlay (&key pull)
  (unless (ui-modal-is 'picker) (setf *picker-pull* pull))
  (ui-modal-toggle (make-ui-modal :name 'picker :on-key 'picker-handle-key :on-button 'picker-handle-button
                                  :on-close 'pk-teardown :panel *pk-panel*)
                   'pk-start))

(defun show-window-picker (&key pull)
  "ウィンドウの一覧を出して、フォーカスするもの (PULL なら持ってくるもの) を選ぶ。開いていれば閉じる。"
  (if (eq *popup-style* :terminal)
      (show-window-picker-terminal :pull pull)
      (show-window-picker-overlay :pull pull)))

;;; ---- 入力 (ui-modal として input.lisp から呼ばれる)
(defun picker-handle-key (kb keycode mods)
  "一覧を出している間のキー。"
  (let ((sym (key-sym kb keycode))
        (ctrl (logtest mods +mod-ctrl+))
        (n (length *pk-matches*)))
    (flet ((move (d) (picker-update :selected (+ *pk-selected* d))))
      (cond
        ((ui-cancel-key-p sym ctrl mods) (ui-modal-close))
        ((key-is sym "Return" "KP_Enter") (picker-choose *pk-selected*))
        ((or (key-is sym "Up" "ISO_Left_Tab") (and ctrl (key-is sym "p" "k"))) (move -1))
        ((or (key-is sym "Down" "Tab") (and ctrl (key-is sym "n" "j"))) (move 1))
        ((key-is sym "Page_Up") (picker-update :selected (max 0 (- *pk-selected* *picker-max-rows*))))
        ((key-is sym "Page_Down")
         (picker-update :selected (min (max 0 (1- n)) (+ *pk-selected* *picker-max-rows*))))
        (t (case (ui-line-edit *pk-line* sym mods (key-text kb keycode))
             (:edit (picker-update :refilter t))
             (:move (pk-render))))))))

(defun picker-handle-button (cx cy)
  "一覧を出している間のクリック。候補の上ならそれを選び、一覧の外なら閉じる。"
  (if (ui-panel-contains-p *pk-panel* cx cy)
      (let ((k (floor (- cy (panel-y *pk-panel*) (pk-rows-y0)) (pk-row-h))))
        (when (< -1 k (min *picker-max-rows* (- (length *pk-matches*) *pk-top*)))
          (picker-choose (+ *pk-top* k))))
      (ui-modal-close)))
