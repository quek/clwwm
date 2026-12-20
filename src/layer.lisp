;;;; wlr-layer-shell: バー / ランチャー / 壁紙などのための層
(in-package #:clwwm)

(defvar *lsurfaces* '())

(defun layer-index (layer)
  (cond ((= layer +layer-background+) +tree-background+)
        ((= layer +layer-bottom+) +tree-bottom+)
        ((= layer +layer-top+) +tree-top+)
        (t +tree-overlay+)))

(defun ls-zone (ls)
  (cffi:mem-ref (ls-surface ls) :int32 +off-lsurf-current-exclusive-zone+))

(defun ls-keyboard-interactive (ls)
  (cffi:mem-ref (ls-surface ls) :int +off-lsurf-current-keyboard-interactive+))

(defun arrange-output-layers (m)
  "モニター M の出力に属する layer surface を配置し、exclusive zone を引いた usable box (x y w h) を返す。"
  (multiple-value-bind (fx fy fw fh) (mon-box m)
    (with-box (full)
      (with-box (usable)
        (set-box full fx fy fw fh)
        (set-box usable fx fy fw fh)
        (let ((mine (remove-if-not
                     (lambda (ls)
                       (cffi:pointer-eq (ls-output ls) (mon-output m)))
                     *lsurfaces*)))
          (flet ((configure (ls)
                   (when (cffi:mem-ref (ls-surface ls) :bool +off-lsurf-initialized+)
                     (wlr-scene-layer-surface-v1-configure (ls-scene ls) full usable))))
            ;; exclusive zone を持つものを先に (usable を縮めるため)、残りはあとで
            (let ((ordered (sort mine #'> :key #'ls-layer)))
              (dolist (ls ordered) (when (plusp (ls-zone ls)) (configure ls)))
              (dolist (ls ordered) (unless (plusp (ls-zone ls)) (configure ls))))))
        (multiple-value-list (box-values usable))))))

(defun update-layer-visibility ()
  "全画面ウィンドウがあるモニターでは、top 層 (bar など) を隠す。overlay (ランチャー等) は残す。"
  (let ((covered (loop for w in *windows*
                       when (and (win-fullscreen w) (visible-p w))
                         collect (win-monitor w))))
    (dolist (ls *lsurfaces*)
      (when (= (ls-layer ls) +tree-top+)
        (let ((m (find (ls-output ls) *monitors* :key #'mon-output :test #'cffi:pointer-eq)))
          (wlr-scene-node-set-enabled (ls-tree ls) (not (member m covered))))))))

(defun arrange-layers ()
  "全モニターの layer surface を配置し、モニターごとの usable box を更新して再配置する。"
  (when *arrange-pending* (return-from arrange-layers))
  (dolist (m *monitors*)
    (setf (mon-usable m) (arrange-output-layers m)))
  (arrange)
  (arrange-lock))

(defun focus-layer (ls)
  (setf *layer-focus* ls)
  (sync-keyboard-focus))

(defun release-layer-focus (ls)
  (when (eq *layer-focus* ls)
    (setf *layer-focus* nil)
    (sync-keyboard-focus)))

(defvar *popup-roots* (make-hash-table)
  "popup の scene tree のアドレス → その popup の木の根 (toplevel / layer surface) の scene tree")

(defun attach-popup (popup parent-tree)
  "xdg popup を PARENT-TREE の下に置く。toplevel / layer surface 共通。
PARENT-TREE は popup の場合もある (サブメニューなど、popup の子の popup)。"
  (let* ((base (cffi:mem-ref popup :pointer +off-popup-base+))
         (tree (wlr-scene-xdg-surface-create parent-tree base))
         (key (cffi:pointer-address tree))
         (root (or (gethash (cffi:pointer-address parent-tree) *popup-roots*) parent-tree))
         (surface (cffi:mem-ref base :pointer +off-xdg-surface-surface+)))
    (setf (cffi:mem-ref base :pointer +off-xdg-surface-data+) tree
          (gethash key *popup-roots*) root)
    (listen-until-destroy
     (sig base +off-xdg-surface-destroy+)
     (list (cons (sig surface +off-surface-commit+)
                 (fn0 (when (cffi:mem-ref base :bool +off-xdg-surface-initial-commit+)
                        (multiple-value-bind (rx ry) (node-coords root)
                          (multiple-value-bind (ax ay aw ah) (mon-box (monitor-at rx ry))
                            (with-box (b)
                              ;; 制約ボックスは、直接の親ではなく木の根 (toplevel / layer surface) の
                              ;; 座標系で渡す (wlroots が popup の位置を根からの位置に直して比べる)
                              (set-box b (- ax rx) (- ay ry) aw ah)
                              (wlr-xdg-popup-unconstrain-from-box popup b))))
                        (wlr-xdg-surface-schedule-configure base)))))
     (lambda () (remhash key *popup-roots*)))))

(defun handle-new-layer-surface (lsurface)
  (let ((output (cffi:mem-ref lsurface :pointer +off-lsurf-output+)))
    (when (cffi:null-pointer-p output)
      (if (and *selmon* (mon-output *selmon*))
          ;; 出力の指定がなければ、選択中のモニターに出す
          (setf (cffi:mem-ref lsurface :pointer +off-lsurf-output+) (mon-output *selmon*))
          (progn (wlr-layer-surface-v1-destroy lsurface)
                 (return-from handle-new-layer-surface))))
    (let* ((layer (layer-index (cffi:mem-ref lsurface :int +off-lsurf-pending-layer+)))
           (scene (wlr-scene-layer-surface-v1-create (aref *layer-trees* layer) lsurface))
           (surface (cffi:mem-ref lsurface :pointer +off-lsurf-surface+))
           (ls (make-lsurf :surface lsurface :scene scene :layer layer)))
      (push ls *lsurfaces*)
      (listen-until-destroy
       (sig lsurface +off-lsurf-destroy+)
       (list
        (cons (sig surface +off-surface-commit+)
              ;; 状態が変わったときだけ。毎 commit に configure を返すと
              ;; クライアントと configure/ack/commit のピンポンになってしまう。
              (fn0 (when (and (cffi:mem-ref lsurface :bool +off-lsurf-initialized+)
                              (or (cffi:mem-ref lsurface :bool +off-lsurf-initial-commit+)
                                  (/= 0 (cffi:mem-ref lsurface :uint32 +off-lsurf-current-committed+))))
                     (arrange-layers))))
        (cons (sig surface +off-surface-map+)
              (fn0 (arrange-layers)
                   ;; ランチャー等のキーボード占有 (top / overlay のみ)
                   (when (and (>= layer +tree-top+) (/= (ls-keyboard-interactive ls) +keyboard-interactive-none+))
                     (focus-layer ls))))
        (cons (sig surface +off-surface-unmap+)
              (fn0 (release-layer-focus ls)
                   (arrange-layers)))
        (cons (sig lsurface +off-lsurf-new-popup+)
              (lambda (popup) (attach-popup popup (ls-tree ls)))))
       (lambda ()
         (release-layer-focus ls)
         (setf *lsurfaces* (remove ls *lsurfaces*))
         (arrange-layers))))))
