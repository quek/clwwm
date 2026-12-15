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

(defun arrange-layers ()
  "layer surface を配置し、exclusive zone を引いた *usable-box* を更新して再配置する。"
  (let ((primary (first *outputs*)))
    (cond
      ((null primary) (setf *usable-box* nil))
      (t
       (multiple-value-bind (fx fy fw fh) (output-box primary)
         (with-box (full)
           (with-box (usable)
             (set-box full fx fy fw fh)
             (set-box usable fx fy fw fh)
             (flet ((configure (ls)
                      (when (cffi:mem-ref (ls-surface ls) :bool +off-lsurf-initialized+)
                        (wlr-scene-layer-surface-v1-configure (ls-scene ls) full usable))))
               ;; exclusive zone を持つものを先に (usable を縮めるため)、残りはあとで
               (let ((ordered (sort (copy-list *lsurfaces*) #'> :key #'ls-layer)))
                 (dolist (ls ordered) (when (plusp (ls-zone ls)) (configure ls)))
                 (dolist (ls ordered) (unless (plusp (ls-zone ls)) (configure ls)))))
             (setf *usable-box* (multiple-value-list (box-values usable))))))))
    (arrange)))

(defun focus-layer (ls)
  (setf *layer-focus* ls)
  (sync-keyboard-focus))

(defun release-layer-focus (ls)
  (when (eq *layer-focus* ls)
    (setf *layer-focus* nil)
    (sync-keyboard-focus)))

(defun attach-popup (popup parent-tree)
  "xdg popup を PARENT-TREE の下に置く。toplevel / layer surface 共通。"
  (let* ((base (cffi:mem-ref popup :pointer +off-popup-base+))
         (tree (wlr-scene-xdg-surface-create parent-tree base))
         (surface (cffi:mem-ref base :pointer +off-xdg-surface-surface+)))
    (setf (cffi:mem-ref base :pointer +off-xdg-surface-data+) tree)
    (listen-until-destroy
     (sig base +off-xdg-surface-destroy+)
     (list (cons (sig surface +off-surface-commit+)
                 (fn0 (when (cffi:mem-ref base :bool +off-xdg-surface-initial-commit+)
                        (multiple-value-bind (ax ay aw ah) (primary-box)
                          (with-box (b)
                            ;; 制約ボックスは親 (ルート surface) の座標系で渡す必要がある
                            (cffi:with-foreign-objects ((rx :int) (ry :int))
                              (wlr-scene-node-coords parent-tree rx ry)
                              (set-box b (- ax (cffi:mem-ref rx :int)) (- ay (cffi:mem-ref ry :int)) aw ah))
                            (wlr-xdg-popup-unconstrain-from-box popup b)))
                        (wlr-xdg-surface-schedule-configure base))))))))

(defun handle-new-layer-surface (lsurface)
  (let ((output (cffi:mem-ref lsurface :pointer +off-lsurf-output+)))
    (when (cffi:null-pointer-p output)
      (if *outputs*
          (setf (cffi:mem-ref lsurface :pointer +off-lsurf-output+) (first *outputs*))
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
              (lambda (popup)
                (attach-popup popup (cffi:mem-ref scene :pointer +off-scene-lsurf-tree+)))))
       (lambda ()
         (release-layer-focus ls)
         (setf *lsurfaces* (remove ls *lsurfaces*))
         (arrange-layers))))))
