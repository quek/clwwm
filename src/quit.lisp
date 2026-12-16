;;;; 終了: 全ウィンドウに閉じる要求を送り、全部閉じたら終了する
;;;;
;;;; 保存していないアプリは確認を出して、閉じない。残っているウィンドウがあるあいだは終了しない
;;;; (一定時間待っても残っていれば、終了をやめる)。強制終了は Mod+Ctrl+Shift+e。
(in-package #:clwwm)

(defvar *quit-timeout* 30 "閉じるのを待つ秒数。これを過ぎても残っていれば、終了をやめる")
(defvar *quit-timer* nil)
(defvar *quit-ticks* nil "待機中なら経過した 0.1 秒の数。NIL なら待機していない")

(defun quit-poll ()
  "0.1 秒ごと: ウィンドウが全部閉じていれば終了。待ちすぎたらやめる。"
  (cond ((null *windows*) (setf *quit-ticks* nil) (quit))
        ((> (incf *quit-ticks*) (* 10 *quit-timeout*))
         (log-line "quit cancelled: ~d window(s) still open" (length *windows*))
         (setf *quit-ticks* nil))
        (t (wl-event-source-timer-update *quit-timer* 100))))

(cffi:defcallback quit-poll-callback :int ((data :pointer))
  (declare (ignore data))
  (handler-case (quit-poll)
    (serious-condition (e)
      (format *error-output* "~&clwwm: quit error: ~a~%" e)
      (setf *quit-ticks* nil)))
  0)

(defun graceful-quit ()
  "全ウィンドウを閉じてから終了する。残っているウィンドウがあれば終了しない。"
  (if (null *windows*)
      (quit)
      (progn
        (unless *quit-timer*
          (setf *quit-timer* (wl-event-loop-add-timer (wl-display-get-event-loop *display*)
                                                      (cffi:callback quit-poll-callback)
                                                      (cffi:null-pointer))))
        (dolist (w (copy-list *windows*))
          (wlr-xdg-toplevel-send-close (win-toplevel w)))
        (log-line "quit: asked ~d window(s) to close" (length *windows*))
        (setf *quit-ticks* 0)
        (wl-event-source-timer-update *quit-timer* 100))))
