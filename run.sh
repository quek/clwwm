#!/usr/bin/env bash
# clwwm を起動する (開発シェル内で)。ホストが Wayland/X11 ならネスト起動になる。
cd "$(dirname "$0")"
exec nix develop --command sbcl --noinform --non-interactive --load run.lisp
