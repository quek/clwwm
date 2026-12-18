;;;; Mod+: で Lisp の式を評価する (clwwm 自身が描く入力欄)
;;;;
;;;; Enter で評価して結果を下に出す。入力欄は開いたままなので、続けて次の式を打てる。
;;;; 空のまま Enter、Esc、Mod を押しながらのキーで閉じる。
;;;; ↑↓ (Ctrl+p / Ctrl+n) で前に打った式、Tab で clwwm の関数名・変数名を補完する。
;;;; 入力欄の中は ← → などで動ける (ui-line-edit)。
;;;; 評価は evaluate-string (eval.lisp) で、コンポジタ本体のスレッドで行う。
;;;; *popup-style* が :terminal なら以前の版 (show-eval-prompt-terminal: ghostty に入力欄を出す)。
(in-package #:clwwm)

(defvar *eval-width* 1000 "入力欄の幅 (px)。モニターが狭ければ縮める")
(defvar *eval-max-lines* 15 "結果を見せる最大の行数 (超えた分は … にする)")
(defvar *eval-max-candidates* 200 "補完の候補を見せる最大の数")

(defvar *ev-line* (make-ui-line) "入力欄 (入力中の式)")
(defvar *ev-output* nil "下に出すもの: (見出し 本文 色)。見出しは NIL でもよい。色は :normal / :error / :dim")
(defvar *ev-history* '() "評価した式 (新しい順)。clwwm を止めるまで残る")
(defvar *ev-history-pos* nil "履歴をたどっている位置 (NIL なら入力中)")
(defvar *ev-draft* "" "履歴をたどり始める前に入力していた式")
(defvar *ev-panel* (make-ui-panel))

(defconstant +ev-pad+ 14)

(defun ev-output-color (kind)
  (case kind (:error *ui-error-color*) (:dim *ui-dim-color*) (t *ui-text-color*)))

(defun ev-render ()
  "入力欄と結果を描き直して、選択中のモニターの中央上寄りに出す。"
  (let ((m (ui-target-monitor)))
    (when m
      (destructuring-bind (&optional label body kind) *ev-output*
        (let* ((pad +ev-pad+)
               (lh (ui-line-height))
               (width (ui-panel-width *eval-width* (nth-value 2 (mon-box m))))
               (inner (- width (* 2 pad)))
               (out-y (+ pad lh 16))
               (body-y (+ out-y (if label (+ lh 4) 0))))
          (ui-panel-present
           *ev-panel* width
           (if *ev-output*
               (+ body-y (ui-text-block-height body inner *eval-max-lines*) pad)
               (+ pad lh pad))
           (lambda (cr)
             (ui-draw-input cr "eval: " *ev-line* pad pad inner)
             (when *ev-output*
               (ui-fill-rect cr pad (+ pad lh 8) inner 1 *ui-dim-color*)
               (when label
                 (ui-text cr label pad out-y :color *ui-dim-color* :width inner))
               (ui-text-block cr body pad body-y inner *eval-max-lines* :color (ev-output-color kind))))))))))

(defun ev-submit ()
  "入力中の式を評価して、結果を出す。空なら閉じる。"
  (let ((text (string-trim " " (line-text *ev-line*))))
    (cond
      ((string= text "") (ui-modal-close))
      (t
       (unless (equal text (first *ev-history*)) (push text *ev-history*))
       (line-set *ev-line* "")
       (setf *ev-history-pos* nil)
       (multiple-value-bind (result error-p) (evaluate-string text)
         ;; 評価した式がほかの画面を開いた (この入力欄は閉じられた) なら、結果は出さない
         (when (ui-modal-is 'eval)
           (setf *ev-output* (list (format nil "> ~a" text) result (if error-p :error :normal)))
           (ev-render)))))))

(defun ev-history-move (d)
  "履歴を D (1 なら古いほう、-1 なら新しいほう) へたどる。"
  (when (and (null *ev-history-pos*) (plusp d))
    (setf *ev-draft* (line-text *ev-line*)))
  (let ((pos (+ (or *ev-history-pos* -1) d)))
    (cond ((< pos 0) (setf *ev-history-pos* nil) (line-set *ev-line* *ev-draft*))
          ((< pos (length *ev-history*))
           (setf *ev-history-pos* pos)
           (line-set *ev-line* (nth pos *ev-history*)))))
  (ev-render))

;;; ---- 補完
(defun symbol-completions (prefix)
  "clwwm パッケージから見える、PREFIX で始まる関数名・変数名 (小文字)。短い順。"
  (let ((up (string-upcase prefix)) (acc '()))
    (do-symbols (s :clwwm)
      (when (and (uiop:string-prefix-p up (symbol-name s))
                 (or (fboundp s) (boundp s)))
        (push s acc)))
    (sort (mapcar (lambda (s) (string-downcase (symbol-name s))) (delete-duplicates acc))
          (lambda (a b) (or (< (length a) (length b))
                            (and (= (length a) (length b)) (string< a b)))))))

(defun common-prefix (strings)
  (reduce (lambda (a b) (subseq a 0 (or (mismatch a b) (length a)))) strings))

(defun ev-complete ()
  "カーソルの前の名前を補完する。候補が 1 つならそれに、複数なら共通の部分まで延ばして候補を出す。"
  (let* ((text (line-text *ev-line*))
         (point (line-point *ev-line*))
         (start (1+ (or (position-if (lambda (c) (find c " ()'`,#\"")) text :from-end t :end point) -1)))
         (prefix (subseq text start point)))
    (when (and (plusp (length prefix)) (not (find #\: prefix)))
      (let ((cands (symbol-completions prefix)))
        (cond ((null cands)
               (setf *ev-output* (list nil "(候補なし)" :dim)))
              (t
               (let ((common (common-prefix cands)))
                 (line-set *ev-line* (concatenate 'string (subseq text 0 start) common (subseq text point))
                           (+ start (length common))))
               (setf *ev-history-pos* nil)
               (when (rest cands)
                 (setf *ev-output*
                       (list (format nil "候補 ~d 個" (length cands))
                             (format nil "~{~a~^  ~}"
                                     (subseq cands 0 (min *eval-max-candidates* (length cands))))
                             :dim)))))))
    (ev-render)))

;;; ---- 入力 (ui-modal として input.lisp から呼ばれる)
(defun ev-handle-key (kb keycode mods)
  (let ((sym (key-sym kb keycode))
        (ctrl (logtest mods +mod-ctrl+)))
    (cond
      ((ui-cancel-key-p sym ctrl mods) (ui-modal-close))
      ((key-is sym "Return" "KP_Enter") (ev-submit))
      ((key-is sym "Tab") (ev-complete))
      ((or (key-is sym "Up") (and ctrl (key-is sym "p"))) (ev-history-move 1))
      ((or (key-is sym "Down") (and ctrl (key-is sym "n"))) (ev-history-move -1))
      (t (case (ui-line-edit *ev-line* sym mods (key-text kb keycode))
           (:edit (setf *ev-history-pos* nil) (ev-render))
           (:move (ev-render)))))))

(defun ev-handle-button (x y)
  "入力欄の外をクリックしたら閉じる。"
  (unless (ui-panel-contains-p *ev-panel* x y)
    (ui-modal-close)))

(defun ev-teardown ()
  "閉じるときの後片付け。"
  (line-set *ev-line* "")
  (setf *ev-output* nil *ev-history-pos* nil))

(defun show-eval-prompt ()
  "Lisp の式の入力欄を出す。すでに出していれば閉じる。"
  (if (eq *popup-style* :terminal)
      (show-eval-prompt-terminal)
      (ui-modal-toggle (make-ui-modal :name 'eval :on-key 'ev-handle-key :on-button 'ev-handle-button
                                      :on-close 'ev-teardown :panel *ev-panel*)
                       'ev-render)))
