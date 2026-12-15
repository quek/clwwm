;; 使い方: nix develop --command sbcl --noinform --load run.lisp
(require :asdf)
(asdf:load-asd (merge-pathnames "clwwm.asd" (or *load-truename* *default-pathname-defaults*)))
(asdf:load-system :clwwm)
(clwwm:main)
