;;;; wl_signal / wl_listener の Lisp 側ラッパ
;;;;
;;;; C 側の container_of の代わりに、listener のアドレスから Lisp クロージャを
;;;; 引くハッシュテーブルを使う。notify コールバックは 1 つだけ。
(in-package #:clwwm)

(defvar *listeners* (make-hash-table :test 'eql)
  "listener のアドレス -> (lambda (data-pointer))")

(cffi:defcallback dispatch-listener :void ((listener :pointer) (data :pointer))
  (let ((fn (gethash (cffi:pointer-address listener) *listeners*)))
    (when fn
      (handler-case (funcall fn data)
        (error (e)
          (format *error-output* "~&clwwm: error in listener: ~a~%" e))))))

(defun add-listener (signal fn)
  "SIGNAL (struct wl_signal*) に FN を登録し、listener ポインタを返す。"
  (let ((l (cffi:foreign-alloc :uint8 :count +sizeof-wl-listener+ :initial-element 0)))
    (setf (cffi:mem-ref l :pointer +off-listener-notify+)
          (cffi:callback dispatch-listener))
    (setf (gethash (cffi:pointer-address l) *listeners*) fn)
    ;; wl_signal_add: wl_list_insert(signal->listener_list.prev, &listener->link)
    (wl-list-insert (cffi:mem-ref signal :pointer 0) l)
    l))

(defun remove-listener (l)
  (when (and l (not (cffi:null-pointer-p l)))
    (wl-list-remove l)
    (remhash (cffi:pointer-address l) *listeners*)
    (cffi:foreign-free l)))

(defun sig (ptr offset)
  "構造体ポインタ PTR の OFFSET にある wl_signal へのポインタ。"
  (cffi:inc-pointer ptr offset))

(defun remove-all-listeners ()
  "残っている全 listener を外す。終了時、wlroots のオブジェクトを破棄する前に呼ぶ
(wlroots は破棄時に「listener が残っていない」ことを assert する)。"
  (let ((all '()))
    (maphash (lambda (addr fn) (declare (ignore fn)) (push addr all)) *listeners*)
    (dolist (addr all)
      (let ((l (cffi:make-pointer addr)))
        (wl-list-remove l)
        (cffi:foreign-free l)))
    (clrhash *listeners*)))

(defmacro fn0 (&body body)
  "データ引数を使わないシグナルハンドラ用の lambda。"
  `(lambda (&rest args) (declare (ignore args)) ,@body))

(defun listen-until-destroy (destroy-signal specs &optional on-destroy)
  "SPECS = ((signal . handler) ...) をすべて登録し、DESTROY-SIGNAL が発火したら
ON-DESTROY を呼んだうえで、全 listener (自分自身を含む) を外す。
オブジェクトごとの「登録 → 破棄時に掃除」の定型をまとめたもの。"
  (let ((group (mapcar (lambda (spec) (add-listener (car spec) (cdr spec))) specs))
        destroy-l)
    (setf destroy-l
          (add-listener destroy-signal
                        ;; ON-DESTROY が失敗しても listener は必ず外す (残ると wlroots が assert する)
                        (fn0 (unwind-protect (when on-destroy (funcall on-destroy))
                               (mapc #'remove-listener group)
                               (remove-listener destroy-l)))))
    group))
