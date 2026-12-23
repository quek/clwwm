#!/usr/bin/env bash
# clwwm を起動する。ホストが Wayland/X11 ならネスト起動になる。
# 開発シェル (direnv か nix develop) の中ならそれを使い、外なら nix develop で入る。
cd "$(dirname "$0")"
cmd=(sbcl --noinform --non-interactive --load run.lisp)
if [ -n "${IN_NIX_SHELL:-}" ]; then
  exec "${cmd[@]}"
fi
exec nix develop --command "${cmd[@]}"
