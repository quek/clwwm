;;;; Mod+space のランチャー: .desktop のアプリや defcmd のコマンドを選んで実行する (clwwm 自身が描く: ui.lisp)
;;;;
;;;; すでにそのアプリのウィンドウがあれば、新しく起動せずにそれをフォーカスする (run-or-focus と同じ)。
;;;; 文字を打つと絞り込み (picker.lisp の fuzzy-match)、上下 / Tab で選んで Enter、Esc でやめる。
;;;; Shift+Enter は起動中でも新しく起動し、Ctrl+Enter は起動中のウィンドウをフォーカス中のフレームへ持ってくる。
(in-package #:clwwm)

(defvar *launcher-max-rows* 12 "一度に見せる候補の数 (それより多ければスクロールする)")
(defvar *launcher-width* 760 "一覧の幅 (px)。モニターが狭ければ縮める")
(defvar *launcher-wrapper-commands*
  '("sh" "bash" "env" "xdg-open" "gio" "gtk-launch" "flatpak" "steam" "wine" "nix" "nix-shell" "nixGL")
  "別のプログラムを起動するだけのコマンド。Exec がこれで始まるアプリは、実行ファイル名ではウィンドウを探さない
(Steam のゲームが Steam 本体のウィンドウにフォーカスしてしまうため)。")

;;; ---------------------------------------------------------------- コマンド (defcmd)
(defstruct (command (:conc-name cmd-))
  "defcmd で定義したコマンド。NAME は一覧に出す名前、DOC は説明 (なければ空文字列)、FN は引数なしの関数。"
  name doc fn)

(defvar *commands* '() "defcmd で定義したコマンド (定義した順)")

(defun register-command (name doc fn)
  "コマンドを登録する。同じ名前のものがあれば、その位置で置き換える。"
  (let* ((new (make-command :name name :doc doc :fn fn))
         (old (member name *commands* :key #'cmd-name :test #'string=)))
    (if old
        (setf (car old) new)
        (setf *commands* (append *commands* (list new))))
    name))

(defmacro defcmd (name lambda-list &body body)
  "ランチャー (Mod+space) から実行できるコマンドを定義する。BODY の先頭の文字列は説明で、一覧に出て絞り込みにも使う。
例: (defcmd neko () \"猫を出す / しまう\" (toggle-neko))
関数は定義しない (名前が clwwm や CL の関数と同じでもよいように)。引数は取れない。"
  (when lambda-list
    (error "defcmd ~a: コマンドは引数を取れない: ~s" name lambda-list))
  (let ((doc (if (and (stringp (first body)) (rest body)) (pop body) "")))
    `(register-command ,(string-downcase name) ,doc (lambda () ,@body))))

(defun run-command (command)
  "COMMAND を実行する。エラーはログに出すだけで、コンポジタは止めない。"
  (log-line "launcher: command ~a" (cmd-name command))
  (handler-case (funcall (cmd-fn command))
    (serious-condition (e) (log-line "launcher: command ~a: ~a" (cmd-name command) e))))

;;; ---------------------------------------------------------------- .desktop を読む
;;; Desktop Entry Specification (freedesktop.org) の、ランチャーに要る部分だけ。

(defstruct (desktop-app (:conc-name app-))
  "アプリ 1 つ。ID は desktop file ID (例 org.gnome.Nautilus.desktop)。NAME / SUB は一覧に出す名前と説明
(ロケールに合わせたもの)。SEARCH は一覧には出さないが絞り込みに使う文字列 (英語の名前、ID、実行ファイル名、Keywords)。
ARGV は Exec を分けたもの (フィールドコードは除いてある)。APP-IDS は、このアプリのウィンドウの app-id の候補。"
  id name sub search argv terminal directory app-ids)

(defun xdg-data-dirs ()
  "XDG_DATA_HOME と XDG_DATA_DIRS (優先順)。"
  (let ((home (or (uiop:getenvp "XDG_DATA_HOME")
                  (namestring (merge-pathnames ".local/share/" (user-homedir-pathname)))))
        (dirs (uiop:split-string (or (uiop:getenvp "XDG_DATA_DIRS") "/usr/local/share:/usr/share")
                                 :separator ":")))
    (remove-duplicates (mapcar #'uiop:ensure-directory-pathname (remove "" (cons home dirs) :test #'string=))
                       :test #'equal :from-end t)))

(defun desktop-files (dir)
  "DIR/applications/ の下の .desktop を (desktop-file-ID . パス) のリストで返す。
ID はサブディレクトリの区切りを - にしたもの (applications/kde/foo.desktop なら kde-foo.desktop)。"
  (let ((root (uiop:ensure-directory-pathname (merge-pathnames "applications/" dir)))
        (result '()))
    (labels ((walk (d prefix)
               (dolist (f (ignore-errors (uiop:directory-files d "*.desktop")))
                 (push (cons (format nil "~a~a.desktop" prefix (pathname-name f)) f) result))
               (dolist (sub (ignore-errors (uiop:subdirectories d)))
                 (walk sub (format nil "~a~a-" prefix (car (last (pathname-directory sub))))))))
      (when (uiop:directory-exists-p root) (walk root "")))
    (nreverse result)))

(defun desktop-unescape (s)
  "値のエスケープ (\\s \\n \\t \\r \\\\) を戻す。"
  (with-output-to-string (out)
    (loop with i = 0 while (< i (length s))
          do (let ((c (char s i)))
               (if (and (char= c #\\) (< (1+ i) (length s)))
                   (let ((e (char s (1+ i))))
                     (write-char (case e (#\s #\Space) (#\n #\Newline) (#\t #\Tab) (#\r #\Return) (t e)) out)
                     (incf i 2))
                   (progn (write-char c out) (incf i)))))))

(defun parse-desktop-file (path)
  "PATH の [Desktop Entry] グループを、キー (Name[ja] などロケール付きもそのまま) -> 値 の hash table で返す。"
  (let ((table (make-hash-table :test #'equal)) (in-entry nil))
    (dolist (line (uiop:read-file-lines path :external-format :utf-8) table)
      (let ((line (string-trim '(#\Space #\Tab #\Return) line)))
        (cond ((or (zerop (length line)) (char= (char line 0) #\#)))
              ((char= (char line 0) #\[)
               (when in-entry (return table)) ; [Desktop Action ...] などは読まない
               (setf in-entry (string= line "[Desktop Entry]")))
              (in-entry
               (let ((eq (position #\= line)))
                 (when eq
                   (let ((key (string-trim " " (subseq line 0 eq))))
                     (unless (nth-value 1 (gethash key table))
                       (setf (gethash key table) (string-trim " " (subseq line (1+ eq))))))))))))))

(defun current-locale-suffixes ()
  "ロケール付きのキーを探す順の接尾辞: ja_JP.UTF-8 なら (\"[ja_JP]\" \"[ja]\")。"
  (let ((lang (or (uiop:getenvp "LC_ALL") (uiop:getenvp "LC_MESSAGES") (uiop:getenvp "LANG") "")))
    (let* ((base (subseq lang 0 (or (position-if (lambda (c) (find c ".@")) lang) (length lang))))
           (us (position #\_ base)))
      (remove-duplicates
       (loop for l in (list base (and us (subseq base 0 us)))
             when (and l (plusp (length l)) (string/= l "C") (string/= l "POSIX"))
               collect (format nil "[~a]" l))
       :test #'string= :from-end t))))

(defun desktop-value (table key &key localized)
  "KEY の値 (エスケープを戻したもの)。LOCALIZED なら、今のロケールの値があればそれ。"
  (let ((raw (or (and localized
                      (some (lambda (suffix) (gethash (concatenate 'string key suffix) table))
                            (current-locale-suffixes)))
                 (gethash key table))))
    (and raw (desktop-unescape raw))))

(defun desktop-list (s)
  "; 区切りの値 (OnlyShowIn など) をリストにする。"
  (and s (remove "" (uiop:split-string s :separator ";") :test #'string=)))

(defun desktop-true-p (table key) (equal (gethash key table) "true"))

(defun split-exec (exec)
  "Exec の値 (エスケープを戻したあと) を引数に分ける。\"...\" の中は空白も 1 つの引数で、\\ で次の文字をそのまま。"
  (let ((args '()) (cur (make-string-output-stream)) (in-arg nil) (quoted nil))
    (loop with i = 0 while (< i (length exec))
          do (let ((c (char exec i)))
               (cond ((and quoted (char= c #\\) (< (1+ i) (length exec)))
                      (write-char (char exec (1+ i)) cur) (incf i))
                     ((char= c #\") (setf quoted (not quoted) in-arg t))
                     ((and (not quoted) (member c '(#\Space #\Tab)))
                      (when in-arg (push (get-output-stream-string cur) args) (setf in-arg nil)))
                     (t (write-char c cur) (setf in-arg t)))
               (incf i)))
    (when in-arg (push (get-output-stream-string cur) args))
    (nreverse args)))

(defun expand-field-codes (args name path)
  "引数のフィールドコードを処理する。ファイルや URL を渡すもの (%f %U など) と %i は消し、%c は名前、%k はファイルのパス、%% は %。
フィールドコードだけの引数はまるごと消す。"
  (loop for arg in args
        for expanded = (with-output-to-string (out)
                         (loop with i = 0 while (< i (length arg))
                               do (let ((c (char arg i)))
                                    (if (and (char= c #\%) (< (1+ i) (length arg)))
                                        (progn (case (char arg (1+ i))
                                                 (#\% (write-char #\% out))
                                                 (#\c (write-string name out))
                                                 (#\k (write-string (namestring path) out)))
                                               (incf i 2))
                                        (progn (write-char c out) (incf i))))))
        unless (and (zerop (length expanded)) (plusp (length arg)))
          collect expanded))

(defun find-executable (name)
  "NAME (絶対パスか、PATH から探す名前) の実行ファイルがあれば、そのパス。"
  (if (find #\/ name)
      (probe-file name)
      (loop for dir in (uiop:split-string (or (uiop:getenv "PATH") "") :separator ":")
            for p = (and (plusp (length dir)) (probe-file (format nil "~a/~a" dir name)))
            when (and p (not (uiop:directory-pathname-p p))) return p)))

(defun current-desktops ()
  (desktop-list (substitute #\; #\: (or (uiop:getenvp "XDG_CURRENT_DESKTOP") ""))))

(defun desktop-entry-shown-p (table)
  "一覧に出すアプリか: Type=Application で、隠す指定がなく、Exec があって、OnlyShowIn / NotShowIn / TryExec に合う。"
  (let ((only (desktop-list (gethash "OnlyShowIn" table)))
        (not-in (desktop-list (gethash "NotShowIn" table)))
        (desktops (current-desktops))
        (try (desktop-value table "TryExec")))
    (and (equal (gethash "Type" table) "Application")
         (not (desktop-true-p table "NoDisplay"))
         (not (desktop-true-p table "Hidden"))
         (gethash "Exec" table)
         (or (null only) (intersection only desktops :test #'string-equal))
         (not (intersection not-in desktops :test #'string-equal))
         (or (null try) (find-executable try)))))

(defun make-app-from-desktop (id path table)
  (let* ((name (or (desktop-value table "Name" :localized t) id))
         (argv (expand-field-codes (split-exec (desktop-value table "Exec")) name path))
         (exe (and argv (file-namestring (first argv))))
         (base-id (subseq id 0 (- (length id) (length ".desktop"))))
         (wm-class (desktop-value table "StartupWMClass")))
    (when argv
      (make-desktop-app
       :id id :name name
       :sub (or (desktop-value table "GenericName" :localized t) (desktop-value table "Comment" :localized t) "")
       :search (format nil "~{~a~^ ~}"
                       (remove nil (list (desktop-value table "Name") base-id exe
                                         (desktop-value table "Keywords" :localized t))))
       :argv argv
       :terminal (desktop-true-p table "Terminal")
       :directory (desktop-value table "Path")
       ;; StartupWMClass があればそれ。Wayland のアプリは desktop file ID を app-id にするのが決まりで、
       ;; 古いアプリは実行ファイル名を使うことが多い (sh や steam など、別のものを起動するだけのコマンドは除く)
       :app-ids (remove-duplicates
                 (remove nil (list wm-class base-id
                                   (and exe (not (member exe *launcher-wrapper-commands* :test #'string=)) exe)))
                 :test #'string-equal)))))

(defun load-desktop-apps ()
  "全ディレクトリの .desktop を読んで、一覧に出すアプリのリスト (名前順) を返す。
同じ ID は優先順の前にあるものだけを使う (XDG_DATA_HOME に Hidden=true を置けば、システムのものを隠せる)。"
  (let ((seen (make-hash-table :test #'equal)) (apps '()))
    (dolist (dir (xdg-data-dirs))
      (loop for (id . path) in (desktop-files dir)
            unless (gethash id seen)
              do (setf (gethash id seen) t)
                 (handler-case
                     (let ((table (parse-desktop-file path)))
                       (when (desktop-entry-shown-p table)
                         (let ((app (make-app-from-desktop id path table)))
                           (when app (push app apps)))))
                   (error (e) (log-line "launcher: ~a: ~a" path e)))))
    (sort apps #'string-lessp :key #'app-name)))

;;; ---------------------------------------------------------------- 起動 / フォーカス
(defun app-id-matches-p (window-app-id ids)
  "ウィンドウの app-id が IDS のどれかと同じか (大文字小文字は区別しない)。
io.github.foo.bar のような逆ドメイン形式なら、最後の部分 (bar) が同じでもよい
(.desktop の名前が bar.desktop で、StartupWMClass を書いていないアプリのため)。"
  (and window-app-id
       (or (member window-app-id ids :test #'string-equal)
           (let ((dot (position #\. window-app-id :from-end t)))
             (and dot (member (subseq window-app-id (1+ dot)) ids :test #'string-equal))))))

(defun app-window (app)
  "APP のウィンドウ (本体を優先し、直近に使ったもの)。"
  (let ((ids (app-app-ids app)))
    (find-window-if (lambda (w) (app-id-matches-p (win-app-id w) ids)))))

(defun shell-quote (s)
  (format nil "'~a'" (uiop:frob-substrings s '("'") "'\\''")))

(defun launch-app (app)
  "APP を新しく起動する。Terminal=true なら *terminal* の中で (-e で) 動かす。"
  (log-line "launcher: start ~a" (app-id app))
  (spawn (if (app-terminal app)
             (format nil "~a -e ~{~a~^ ~}" *terminal* (mapcar #'shell-quote (app-argv app)))
             (app-argv app))
         :directory (app-directory app)))

(defun launch-or-focus (app &key new pull)
  "APP のウィンドウがあればフォーカスする (PULL ならフォーカス中のフレームへ持ってくる)。なければ、または NEW なら起動する。"
  (let ((w (and (not new) (app-window app))))
    (cond ((null w) (launch-app app))
          (pull (pull-window w))
          (t (focus-and-show w)))))

;;; ---------------------------------------------------------------- 一覧
(defstruct (ln-match (:conc-name lm-))
  "絞り込んだ結果の 1 行。APP はアプリ (desktop-app) かコマンド (command)。WIN はそのアプリの起動中のウィンドウ (開いたときのもの)。
NAME-HITS / SUB-HITS は一致した文字の位置。SCORE が小さいほど上。"
  app win name-hits sub-hits score)

(defvar *ln-apps* '() "開いたときの候補 (ln-match の雛形: 起動中のアプリを直近に使った順、コマンドを定義順、残りのアプリを名前順)")
(defvar *ln-line* (make-ui-line) "入力欄 (絞り込む文字列)")
(defvar *ln-matches* #() "*ln-line* の文字列で絞り込んだ候補 (vector)")
(defvar *ln-selected* 0)
(defvar *ln-top* 0 "見えている先頭の位置 (スクロール)")
(defvar *ln-panel* (make-ui-panel))

(defun ln-texts (entry)
  "ENTRY (desktop-app か command) の名前、説明、検索用の文字列。"
  (if (command-p entry)
      (values (cmd-name entry) (cmd-doc entry) "")
      (values (app-name entry) (app-sub entry) (app-search entry))))

(defun ln-match-app (base terms)
  "BASE (ln-match) のアプリかコマンドが語 TERMS の全部に一致すれば、一致の位置と点数を入れた ln-match を返す。
語ごとに、名前・説明・検索用の文字列 (英語名や実行ファイル名。色は付けない) のうち狭く一致するものを使う。"
  (multiple-value-bind (name sub search) (ln-texts (lm-app base))
    (let ((name-hits '()) (sub-hits '()) (score 0))
      (dolist (term terms (make-ln-match :app (lm-app base) :win (lm-win base)
                                         :name-hits name-hits :sub-hits sub-hits :score score))
        (multiple-value-bind (nh nspan) (fuzzy-match term name)
          (multiple-value-bind (hh hspan) (fuzzy-match term search)
            (multiple-value-bind (sh sspan) (fuzzy-match term sub)
              (cond ((and nh (or (null hh) (<= nspan hspan)))
                     (setf name-hits (union name-hits nh))
                     (incf score (+ (* 10 nspan) (first nh))))
                    (hh (incf score (+ (* 10 hspan) (first hh) 5)))
                    (sh (setf sub-hits (union sub-hits sh))
                        (incf score (+ (* 10 sspan) (first sh) 20)))
                    (t (return nil))))))))))

(defun ln-filter ()
  (let* ((terms (remove "" (uiop:split-string (line-text *ln-line*) :separator " ") :test #'string=))
         (matches (if terms
                      (stable-sort (loop for base in *ln-apps*
                                         for m = (ln-match-app base terms)
                                         when m collect m)
                                   #'< :key #'lm-score)
                      *ln-apps*)))
    (setf *ln-matches* (coerce matches 'vector))))

(defun ln-clamp-selection ()
  (let ((n (length *ln-matches*)))
    (setf *ln-selected* (if (zerop n) 0 (mod *ln-selected* n)))
    (cond ((< *ln-selected* *ln-top*) (setf *ln-top* *ln-selected*))
          ((>= *ln-selected* (+ *ln-top* *launcher-max-rows*))
           (setf *ln-top* (1+ (- *ln-selected* *launcher-max-rows*)))))
    (setf *ln-top* (max 0 (min *ln-top* (- n *launcher-max-rows*))))))

(defun ln-draw-header (cr width)
  (let ((pad +pk-pad+)
        (count (format nil "~d / ~d" (length *ln-matches*) (length *ln-apps*))))
    (ui-draw-input cr "起動: " *ln-line* pad (+ pad 4) (- width (* 2 pad) (ui-text-size count) 16))
    (ui-text cr count (- width pad) (+ pad 4) :right t :color *ui-dim-color*)
    (ui-fill-rect cr pad (+ pad (pk-row-h) 3) (- width (* 2 pad)) 1 *ui-dim-color*)))

(defun ln-draw-row (cr match ry width selected)
  "候補 1 行: 名前 (幅の 1/3)、説明、右端に「起動中」か「コマンド」。"
  (let* ((pad +pk-pad+) (entry (lm-app match)) (ty (+ ry 4))
         (name-w (floor (- width (* 2 pad)) 3))
         (tail-w (progn
                   (when selected
                     (ui-fill-rect cr (- pad 6) ry (- width (* 2 (- pad 6))) (pk-row-h) *ui-selection-color* :radius 6))
                   (let ((tail (cond ((lm-win match) "起動中") ((command-p entry) "コマンド"))))
                     (if tail (ui-text cr tail (- width pad) ty :right t :color *ui-dim-color*) 0)))))
    (multiple-value-bind (name sub) (ln-texts entry)
      (ui-text cr name pad ty :width (- name-w 12) :hits (lm-name-hits match))
      (ui-text cr sub (+ pad name-w) ty :color *ui-dim-color*
               :width (- width (* 2 pad) name-w tail-w 16) :hits (lm-sub-hits match)))))

(defun ln-render ()
  (let* ((n (length *ln-matches*))
         (m (ui-target-monitor))
         (width (ui-panel-width *launcher-width* (if m (nth-value 2 (mon-box m)) 0)))
         (height (+ (pk-rows-y0) (* (max 1 (min n *launcher-max-rows*)) (pk-row-h)) +pk-pad+)))
    (ui-panel-present
     *ln-panel* width height
     (lambda (cr)
       (ln-draw-header cr width)
       (if (zerop n)
           (ui-text cr "(該当なし)" +pk-pad+ (+ (pk-rows-y0) 4) :color *ui-dim-color*)
           (loop for i from *ln-top* below (min n (+ *ln-top* *launcher-max-rows*))
                 for ry from (pk-rows-y0) by (pk-row-h)
                 do (ln-draw-row cr (aref *ln-matches* i) ry width (= i *ln-selected*))))))))

(defun ln-teardown ()
  (setf *ln-apps* '() *ln-matches* #())
  (line-set *ln-line* ""))

(defun launcher-choose (index &key new pull)
  "閉じて、候補 INDEX のアプリをフォーカスするか起動する。コマンドなら実行する (NEW と PULL は関係ない)。"
  (let ((match (and (< -1 index (length *ln-matches*)) (aref *ln-matches* index))))
    (ui-modal-close)
    (when match
      (let ((entry (lm-app match)))
        (if (command-p entry)
            (run-command entry)
            (launch-or-focus entry :new new :pull pull))))))

(defun launcher-update (&key (selected *ln-selected*) refilter)
  (setf *ln-selected* selected)
  (when refilter (ln-filter) (setf *ln-selected* 0 *ln-top* 0))
  (ln-clamp-selection)
  (ln-render))

(defun mru-rank (w)
  (or (position w *mru*) (+ (length *mru*) (or (position w *windows*) 0))))

(defun ln-start ()
  "アプリを読んで一覧を出す。起動中のアプリ (直近に使った順)、コマンド、残りのアプリの順に並べる。"
  (let* ((bases (mapcar (lambda (app) (make-ln-match :app app :win (app-window app) :score 0))
                        (load-desktop-apps)))
         (running (stable-sort (remove-if-not #'lm-win bases) #'< :key (lambda (m) (mru-rank (lm-win m))))))
    (setf *ln-top* 0 *ln-selected* 0
          *ln-apps* (append running
                            (mapcar (lambda (c) (make-ln-match :app c :score 0)) *commands*)
                            (remove-if #'lm-win bases))))
  (ln-filter)
  (ln-clamp-selection)
  (ln-render))

(defun show-launcher ()
  "アプリとコマンドのランチャーを出す。開いていれば閉じる。"
  (ui-modal-toggle (make-ui-modal :name 'launcher :on-key 'launcher-handle-key :on-button 'launcher-handle-button
                                  :on-close 'ln-teardown :panel *ln-panel*)
                   'ln-start))

;;; ---- 入力 (ui-modal として input.lisp から呼ばれる)
(defun launcher-handle-key (kb keycode mods)
  (let ((sym (key-sym kb keycode))
        (ctrl (logtest mods +mod-ctrl+))
        (n (length *ln-matches*)))
    (flet ((move (d) (launcher-update :selected (+ *ln-selected* d))))
      (cond
        ((ui-cancel-key-p sym ctrl mods) (ui-modal-close))
        ((key-is sym "Return" "KP_Enter")
         (launcher-choose *ln-selected* :new (logtest mods +mod-shift+) :pull ctrl))
        ((or (key-is sym "Up" "ISO_Left_Tab") (and ctrl (key-is sym "p" "k"))) (move -1))
        ((or (key-is sym "Down" "Tab") (and ctrl (key-is sym "n" "j"))) (move 1))
        ((key-is sym "Page_Up") (launcher-update :selected (max 0 (- *ln-selected* *launcher-max-rows*))))
        ((key-is sym "Page_Down")
         (launcher-update :selected (min (max 0 (1- n)) (+ *ln-selected* *launcher-max-rows*))))
        ((ui-paste-key-p sym mods) (ui-line-paste *ln-line* (lambda () (launcher-update :refilter t))))
        (t (case (ui-line-edit *ln-line* sym mods (key-text kb keycode))
             (:edit (launcher-update :refilter t))
             (:move (ln-render))))))))

(defun launcher-handle-button (cx cy)
  (if (ui-panel-contains-p *ln-panel* cx cy)
      (let ((k (floor (- cy (panel-y *ln-panel*) (pk-rows-y0)) (pk-row-h))))
        (when (< -1 k (min *launcher-max-rows* (- (length *ln-matches*) *ln-top*)))
          (launcher-choose (+ *ln-top* k))))
      (ui-modal-close)))
