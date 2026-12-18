;;;; ext-session-lock-v1: 画面ロック (Noctalia / swaylock など)
;;;;
;;;; ロック中は、ほかの層 (ウィンドウ / layer surface) を隠し、*lock-tree* だけを見せる。
;;;; *lock-tree* には、出力全体を覆う不透明な矩形と、その上にロッククライアントの surface (出力ごとに 1 つ) を置く。
;;;; キーボードとポインタはロック surface にだけ送る (input.lisp / wm.lisp が (locked-p) を見る)。
;;;; ロッククライアントが unlock せずに落ちたら、ロックしたまま (矩形だけを見せる)。
;;;; 新しいロッククライアント (noctalia session lock など) が引き継げる。REPL からは (force-unlock)。
(in-package #:clwwm)

;; ffi.lisp は reload されないので、ここで宣言する
(defwl "wlr_session_lock_manager_v1_create" wlr-session-lock-manager-v1-create :pointer (d :pointer))
(defwl "wlr_session_lock_v1_send_locked" wlr-session-lock-v1-send-locked :void (lock :pointer))
(defwl "wlr_session_lock_v1_destroy" wlr-session-lock-v1-destroy :void (lock :pointer))
(defwl "wlr_session_lock_surface_v1_configure" wlr-session-lock-surface-v1-configure :uint32
  (ls :pointer) (w :uint32) (h :uint32))

(defvar *lock-color* '(0.0 0.0 0.0 1.0)
  "ロック中、ロック surface がまだ無い (またはロッククライアントが落ちた) 出力に出す色。")

(defstruct (lock-surf (:conc-name lks-))
  "ロック surface。handle = wlr_session_lock_surface_v1*, tree = その scene tree、size = 最後に configure した (w h)。"
  handle surface tree mapped size)

(defun lks-output (lks) (cffi:mem-ref (lks-handle lks) :pointer +off-lock-surface-output+))

(defun locked-p ()
  "画面がロックされている (ロッククライアントが落ちたあとも含む) とき T。"
  (and *lock-state* t))

;;; ---------------------------------------------------------------- 表示
(defun ensure-lock-tree ()
  "*lock-tree* (最前面) と、その中の目隠しの矩形を作る。"
  (unless *lock-tree*
    (setf *lock-tree* (wlr-scene-tree-create *scene*)
          *lock-rect* (color-array *lock-color*
                                   (lambda (c) (wlr-scene-rect-create *lock-tree* 0 0 c))))
    (wlr-scene-node-set-enabled *lock-tree* nil)))

(defun set-unlocked-trees-enabled (on)
  "ロック中に隠す層 (ウィンドウと layer surface) を ON / OFF する。"
  (wlr-scene-node-set-enabled *windows-tree* on)
  (loop for tree across *layer-trees* when tree do (wlr-scene-node-set-enabled tree on)))

(defun arrange-lock ()
  "目隠しの矩形を全出力に広げ、ロック surface を各出力に合わせて置き直す。ロック中でなければ何もしない。"
  (when (and (locked-p) *lock-tree*)
    (wlr-scene-node-raise-to-top *lock-tree*)
    ;; 矩形は全出力を囲む箱にする
    (let ((x0 0) (y0 0) (x1 0) (y1 0) (first t))
      (dolist (m *all-monitors*)
        (when (mon-output m)
          (multiple-value-bind (x y w h) (mon-box m)
            (when (and (plusp w) (plusp h))
              (if first
                  (setf x0 x y0 y x1 (+ x w) y1 (+ y h) first nil)
                  (setf x0 (min x0 x) y0 (min y0 y) x1 (max x1 (+ x w)) y1 (max y1 (+ y h))))))))
      (wlr-scene-node-set-position *lock-rect* x0 y0)
      (wlr-scene-rect-set-size *lock-rect* (- x1 x0) (- y1 y0)))
    (dolist (lks *lock-surfaces*)
      (let ((m (find (lks-output lks) *monitors* :key #'mon-output :test #'cffi:pointer-eq)))
        (cond (m
               (multiple-value-bind (x y w h) (mon-box m)
                 (wlr-scene-node-set-position (lks-tree lks) x y)
                 (wlr-scene-node-set-enabled (lks-tree lks) t)
                 ;; 大きさが変わったときだけ configure する
                 (unless (equal (lks-size lks) (list w h))
                   (setf (lks-size lks) (list w h))
                   (wlr-session-lock-surface-v1-configure (lks-handle lks) w h))))
              (t (wlr-scene-node-set-enabled (lks-tree lks) nil)))))
    (maybe-send-locked)))

;;; ---------------------------------------------------------------- フォーカス
(defun lock-focus-surface ()
  "ロック中にキーボードを渡す wlr_surface: 選択中のモニターのロック surface、なければ map 済みの最初のもの。NIL もある。"
  (let* ((mapped (remove-if-not #'lks-mapped *lock-surfaces*))
         (here (and *selmon* (mon-output *selmon*)
                    (find (mon-output *selmon*) mapped :key #'lks-output :test #'cffi:pointer-eq)))
         (lks (or here (first mapped))))
    (and lks (lks-surface lks))))

(defun lock-surface-p (surface)
  (and surface (find surface *lock-surfaces* :key #'lks-surface :test #'cffi:pointer-eq) t))

(defun refresh-lock-input ()
  "ロック / 解除のあと、キーボードとポインタのフォーカスを今の状態に合わせ直す。"
  (sync-keyboard-focus)
  (wlr-seat-pointer-notify-clear-focus *seat*)
  (multiple-value-bind (cx cy) (cursor-pos)
    (update-pointer-focus cx cy 0)))

;;; ---------------------------------------------------------------- ロックの寿命
(defun maybe-send-locked ()
  "使っている全出力にロック surface が map されたら、ロッククライアントへ locked を (1 回だけ) 送る。"
  (when (and *lock* (not *lock-sent*)
             (every (lambda (m)
                      (find-if (lambda (lks) (and (lks-mapped lks)
                                                  (cffi:pointer-eq (lks-output lks) (mon-output m))))
                               *lock-surfaces*))
                    *monitors*))
    (setf *lock-sent* t)
    (wlr-session-lock-v1-send-locked *lock*)
    (log-line "clwwm: session locked")))

(defun enter-lock ()
  (ensure-lock-tree)
  (ui-modal-close)
  (setf *lock-state* :locked)
  (when *grab* (end-grab))
  (deactivate-constraint)
  (set-unlocked-trees-enabled nil)
  (wlr-scene-node-set-enabled *lock-tree* t)
  (arrange-lock)
  (refresh-lock-input))

(defun leave-lock ()
  (setf *lock-state* nil *lock* nil *lock-sent* nil)
  (when *lock-tree* (wlr-scene-node-set-enabled *lock-tree* nil))
  (set-unlocked-trees-enabled t)
  (arrange-layers)
  (refresh-lock-input)
  (log-line "clwwm: session unlocked"))

(defun force-unlock ()
  "ロックを解く (ロッククライアントが落ちて、ロックしたままになったときの非常口。REPL から呼ぶ)。"
  (when *lock*
    (let ((lock *lock*))
      (setf *lock* nil)
      (wlr-session-lock-v1-destroy lock)))
  (when (locked-p) (leave-lock))
  :unlocked)

(defun handle-new-lock-surface (handle)
  (let* ((surface (cffi:mem-ref handle :pointer +off-lock-surface-surface+))
         (tree (wlr-scene-subsurface-tree-create *lock-tree* surface))
         (lks (make-lock-surf :handle handle :surface surface :tree tree)))
    (push lks *lock-surfaces*)
    (listen-until-destroy
     (sig handle +off-lock-surface-destroy+)
     (list (cons (sig surface +off-surface-map+)
                 (fn0 (setf (lks-mapped lks) t)
                      (maybe-send-locked)
                      (sync-keyboard-focus)
                      (multiple-value-bind (cx cy) (cursor-pos)
                        (update-pointer-focus cx cy 0))))
           (cons (sig surface +off-surface-unmap+)
                 (fn0 (setf (lks-mapped lks) nil)
                      (sync-keyboard-focus))))
     (lambda ()
       (setf *lock-surfaces* (remove lks *lock-surfaces*))
       (wlr-scene-node-destroy tree)
       (when (locked-p) (sync-keyboard-focus))))
    (arrange-lock)))

(defun handle-new-lock (lock)
  (cond
    ;; すでに生きているロッククライアントがいれば断る (wlroots が finished を送る)
    (*lock*
     (log-line "clwwm: session lock refused: already locked")
     (wlr-session-lock-v1-destroy lock))
    (t
     ;; 落ちたロッククライアントの後を引き継ぐ場合も、ここに来る
     (setf *lock* lock *lock-sent* nil)
     (let ((unlocked nil))
       (listen-until-destroy
        (sig lock +off-session-lock-destroy+)
        (list (cons (sig lock +off-session-lock-new-surface+) #'handle-new-lock-surface)
              (cons (sig lock +off-session-lock-unlock+)
                    (fn0 (setf unlocked t)
                         (when (eq *lock* lock) (leave-lock)))))
        (lambda ()
          (when (eq *lock* lock)
            (setf *lock* nil *lock-sent* nil)
            (unless unlocked
              ;; unlock なしに消えた (クライアントが落ちた): ロックしたまま、目隠しだけを見せる
              (log-line "clwwm: session lock client died; staying locked (run a locker again, or (force-unlock) from the REPL)")))))
       (enter-lock)))))

(defun setup-session-lock ()
  (add-listener (sig (wlr-session-lock-manager-v1-create *display*) +off-session-lock-manager-new-lock+)
                #'handle-new-lock))
