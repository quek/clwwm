;;;; Mod+: で Lisp の式を評価する (clwwm 自身が描く入力欄)
;;;;
;;;; Enter で評価して結果を下に出す。入力欄は開いたままなので、続けて次の式を打てる。
;;;; 空のまま Enter、Esc、Mod を押しながらのキーで閉じる。
;;;; ↑↓ (Ctrl+p / Ctrl+n) で前に打った式、Tab で clwwm の関数名・変数名を補完する。
;;;; 入力欄の中は ← → などで動ける (ui-line-edit)。Ctrl+y / Ctrl+v で貼り付け。
;;;; Ctrl+c (Alt+w) か、結果をクリックすると、結果をクリップボードにコピーする。
;;;; 評価 (eval-text) はコンポジタ本体のスレッドで行う。
(in-package #:clwwm)

(defvar *eval-width* 1000 "入力欄の幅 (px)。モニターが狭ければ縮める")
(defvar *eval-max-lines* 15 "結果を見せる最大の行数 (超えた分は … にする)")
(defvar *eval-max-candidates* 200 "補完の候補を見せる最大の数")

(defvar *ev-line* (make-ui-line) "入力欄 (入力中の式)")
(defvar *ev-output* nil "入力欄の下に出しているもの (ev-out)")
(defvar *ev-history* '() "評価した式 (新しい順)。clwwm を止めるまで残る")
(defvar *ev-history-pos* nil "履歴をたどっている位置 (NIL なら入力中)")
(defvar *ev-draft* "" "履歴をたどり始める前に入力していた式")
(defvar *ev-panel* (make-ui-panel))

(defconstant +ev-pad+ 14)

(defstruct (ev-out (:conc-name out-))
  "入力欄の下に出すもの。LABEL は見出し (NIL でもよい)、KIND は色 (:normal / :error / :dim)。
RESULT は評価の結果 (eval-text の 3 つの値のリスト。補完の候補などなら NIL)。COPIED はコピーしたか。"
  label body (kind :normal) result copied)

;;; ---- 評価
(defmacro with-eval-printing (&body body)
  "結果を見せるときの印字の設定 (長いリストや深い入れ子は … で切る)。"
  `(let ((*print-pretty* nil) (*print-length* 50) (*print-level* 5))
     ,@body))

(defun eval-text (text)
  "TEXT の式を clwwm パッケージで順に評価する。(values 標準出力 最後の式の値のリスト エラー)。
エラーはコンポジタを止めずに、condition として返す。"
  (let ((out (make-string-output-stream)) (values '()) (err nil))
    (let ((*standard-output* out) (*error-output* out)
          (*package* (find-package :clwwm)))
      (with-eval-printing
        (handler-case
            (with-input-from-string (in text)
              (loop for form = (read in nil in)
                    until (eq form in)
                    do (setf values (multiple-value-list (eval form)))))
          (serious-condition (e) (setf err e)))))
    (values (get-output-stream-string out) values err)))

(defmacro printing-safely (&body body)
  "BODY (値やエラーを文字列にする) が、印字の途中でエラーになっても止まらないように。"
  `(handler-case (progn ,@body)
     (error (e) (format nil "(印字できません: ~a)" (ignore-errors (princ-to-string e))))))

(defun eval-result-text (output values err)
  "eval-text の結果を見せる文字列にする (長ければ 3000 文字で切る)。"
  (let ((s (printing-safely
             (with-eval-printing
               (with-output-to-string (o)
                 (write-string output o)
                 (fresh-line o)
                 (cond (err (format o "エラー: ~a" err))
                       (values (format o "=> ~{~s~^, ~}" values))
                       (t (write-string "=> (値なし)" o))))))))
    (if (> (length s) 3000) (concatenate 'string (subseq s 0 3000) "…") s)))

(defun eval-copy-text (output values err)
  "結果のうちコピーするもの: 最初の値 (多値の残りは付け足しなので除く)。文字列ならそのまま、ほかは Lisp の表記で。
値がない (か NIL) で何か表示したなら、表示したもの。エラーならエラーの文。"
  (printing-safely
   (let ((v (first values)))
    (cond (err (princ-to-string err))
          ((and (null v) (plusp (length output))) output)
          ((null values) "")
          ((stringp v) v)
          ;; 循環した構造でも止まらないように
          (t (let ((*print-pretty* t) (*print-circle* t) (*print-length* nil) (*print-level* nil))
               (prin1-to-string v)))))))

;;; ---- 表示
(defun ev-output-color (kind)
  (case kind (:error *ui-error-color*) (:dim *ui-dim-color*) (t *ui-text-color*)))

(defun ev-separator-y ()
  "入力欄と結果の間の区切り線の位置 (panel の中)。これより下が結果。"
  (+ +ev-pad+ (ui-line-height) 8))

(defun ev-render ()
  "入力欄と結果を描き直して、選択中のモニターの中央上寄りに出す。"
  (let ((m (ui-target-monitor))
        (o *ev-output*))
    (when m
      (let* ((pad +ev-pad+)
             (lh (ui-line-height))
             (width (ui-panel-width *eval-width* (nth-value 2 (mon-box m))))
             (inner (- width (* 2 pad)))
             (out-y (+ (ev-separator-y) 8))
             (body-y (+ out-y (if (and o (out-label o)) (+ lh 4) 0))))
        (ui-panel-present
         *ev-panel* width
         (if o
             (+ body-y (ui-text-block-height (out-body o) inner *eval-max-lines*) pad)
             (+ pad lh pad))
         (lambda (cr)
           (ui-draw-input cr "eval: " *ev-line* pad pad inner)
           (when o
             (ui-fill-rect cr pad (ev-separator-y) inner 1 *ui-dim-color*)
             ;; 見出し。評価の結果なら右端にコピーの案内
             (let ((hint (and (out-result o) (if (out-copied o) "コピーしました" "Ctrl+c でコピー"))))
               (when (out-label o)
                 (ui-text cr (out-label o) pad out-y :color *ui-dim-color*
                          :width (- inner (if hint (+ (ui-text-size hint) 16) 0))))
               (when hint
                 (ui-text cr hint (- width pad) out-y :right t :color *ui-dim-color*)))
             (ui-text-block cr (out-body o) pad body-y inner *eval-max-lines*
                            :color (ev-output-color (out-kind o))))))))))

(defun ev-submit ()
  "入力中の式を評価して、結果を出す。空なら閉じる。"
  (let ((text (string-trim " " (line-text *ev-line*))))
    (cond
      ((string= text "") (ui-modal-close))
      (t
       (unless (equal text (first *ev-history*)) (push text *ev-history*))
       (line-set *ev-line* "")
       (setf *ev-history-pos* nil)
       (let ((result (multiple-value-list (eval-text text))))
         ;; 評価した式がほかの画面を開いた (この入力欄は閉じられた) なら、結果は出さない
         (when (ui-modal-is 'eval)
           (setf *ev-output* (make-ev-out :label (format nil "> ~a" text)
                                          :body (apply #'eval-result-text result)
                                          :kind (if (third result) :error :normal)
                                          :result result))
           (ev-render)))))))

(defun ev-copy ()
  "評価の結果をクリップボードにコピーする (コピーする文字列はここで初めて作る)。"
  (let* ((o *ev-output*)
         (text (and o (out-result o) (apply #'eval-copy-text (out-result o)))))
    (when (and (plusp (length text)) (ui-copy text))
      (setf (out-copied o) t)
      (ev-render))))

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
               (setf *ev-output* (make-ev-out :body "(候補なし)" :kind :dim)))
              (t
               (let ((common (common-prefix cands)))
                 (line-set *ev-line* (concatenate 'string (subseq text 0 start) common (subseq text point))
                           (+ start (length common))))
               (setf *ev-history-pos* nil)
               (when (rest cands)
                 (setf *ev-output*
                       (make-ev-out :label (format nil "候補 ~d 個" (length cands))
                                    :body (format nil "~{~a~^  ~}"
                                                  (subseq cands 0 (min *eval-max-candidates* (length cands))))
                                    :kind :dim)))))))
    (ev-render)))

;;; ---- 入力 (ui-modal として input.lisp から呼ばれる)
(defun ev-handle-key (kb keycode mods)
  (let ((sym (key-sym kb keycode))
        (ctrl (logtest mods +mod-ctrl+)))
    (cond
      ((ui-cancel-key-p sym ctrl mods) (ui-modal-close))
      ((key-is sym "Return" "KP_Enter") (ev-submit))
      ((key-is sym "Tab") (ev-complete))
      ((or (and ctrl (key-is sym "c")) (and (logtest mods +mod-alt+) (key-is sym "w"))) (ev-copy))
      ((ui-paste-key-p sym mods)
       (ui-line-paste *ev-line* (lambda () (setf *ev-history-pos* nil) (ev-render))))
      ((or (key-is sym "Up") (and ctrl (key-is sym "p"))) (ev-history-move 1))
      ((or (key-is sym "Down") (and ctrl (key-is sym "n"))) (ev-history-move -1))
      (t (case (ui-line-edit *ev-line* sym mods (key-text kb keycode))
           (:edit (setf *ev-history-pos* nil) (ev-render))
           (:move (ev-render)))))))

(defun ev-handle-button (x y)
  "結果をクリックしたらコピーする。入力欄の外をクリックしたら閉じる。"
  (cond ((not (ui-panel-contains-p *ev-panel* x y)) (ui-modal-close))
        ((> (- y (panel-y *ev-panel*)) (ev-separator-y)) (ev-copy))))

(defun ev-teardown ()
  "閉じるときの後片付け。"
  (line-set *ev-line* "")
  (setf *ev-output* nil *ev-history-pos* nil))

(defun show-eval-prompt ()
  "Lisp の式の入力欄を出す。すでに出していれば閉じる。"
  (ui-modal-toggle (make-ui-modal :name 'eval :on-key 'ev-handle-key :on-button 'ev-handle-button
                                  :on-close 'ev-teardown :panel *ev-panel*)
                   'ev-render))
