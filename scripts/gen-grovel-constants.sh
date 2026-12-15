#!/usr/bin/env bash
# 手書きの "name|C式" 表から grovel 定義を作る (constant は #ifdef 判定されるので define を経由する)
while IFS='|' read -r lisp expr; do
  [ -z "$lisp" ] && continue
  c="CLWWM_$(echo "$lisp" | tr -d '+' | tr 'a-z-' 'A-Z_')"
  printf '(define "%s" "%s")\n(constant (%s "%s"))\n' "$c" "$expr" "$lisp" "$c"
done
