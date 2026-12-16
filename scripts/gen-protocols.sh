#!/usr/bin/env bash
# wlroots のヘッダが要求する、プロトコルのサーバヘッダを生成する
set -euo pipefail
out="${1:?usage: gen-protocols.sh OUTDIR}"
mkdir -p "$out"
pdir="$(pkg-config --variable=pkgdatadir wayland-protocols)"
gen() { # name xml
  [ -f "$out/$1-protocol.h" ] || wayland-scanner server-header "$2" "$out/$1-protocol.h"
}
gen xdg-shell "$pdir/stable/xdg-shell/xdg-shell.xml"
# layer-shell は wlr-protocols の XML から生成する
wlr="$(pkg-config --variable=pkgdatadir wlr-protocols)"
gen wlr-layer-shell-unstable-v1 "$wlr/unstable/wlr-layer-shell-unstable-v1.xml"
gen cursor-shape-v1 "$pdir/staging/cursor-shape/cursor-shape-v1.xml"
gen tablet-v2 "$pdir/stable/tablet/tablet-v2.xml"
gen pointer-constraints-unstable-v1 "$pdir/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml"
gen relative-pointer-unstable-v1 "$pdir/unstable/relative-pointer/relative-pointer-unstable-v1.xml"
