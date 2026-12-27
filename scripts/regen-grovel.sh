#!/usr/bin/env bash
# src/grovel-constants.txt から src/grovel.lisp を再生成する
cd "$(dirname "$0")/.."
{
cat <<'HDR'
;;;; 自動生成: scripts/regen-grovel.sh (入力: src/grovel-constants.txt)
;;;; C 構造体のサイズ/オフセットを C コンパイラから取得する
(in-package #:clwwm)

(include "stddef.h" "time.h" "wayland-server-core.h"
         "wlr/backend.h" "wlr/render/allocator.h" "wlr/render/wlr_renderer.h"
         "wlr/types/wlr_compositor.h" "wlr/types/wlr_subcompositor.h"
         "wlr/types/wlr_data_device.h" "wlr/types/wlr_output.h"
         "wlr/types/wlr_output_layout.h" "wlr/types/wlr_scene.h"
         "wlr/types/wlr_seat.h" "wlr/types/wlr_xdg_shell.h"
         "wlr/types/wlr_cursor.h" "wlr/types/wlr_keyboard.h"
         "wlr/types/wlr_pointer.h" "wlr/types/wlr_input_device.h"
         "wlr/types/wlr_xcursor_manager.h" "wlr/types/wlr_linux_drm_syncobj_v1.h" "wlr/types/wlr_pointer_constraints_v1.h" "wlr/types/wlr_xdg_activation_v1.h" "wlr/types/wlr_relative_pointer_v1.h" "wlr/types/wlr_xdg_decoration_v1.h" "wlr/types/wlr_xdg_toplevel_icon_v1.h"
         "wlr/types/wlr_cursor_shape_v1.h" "wlr/types/wlr_layer_shell_v1.h" "wlr/types/wlr_virtual_keyboard_v1.h" "wlr/types/wlr_virtual_pointer_v1.h"
         "wlr/types/wlr_text_input_v3.h" "wlr/types/wlr_input_method_v2.h" "wlr/types/wlr_session_lock_v1.h" "wlr/types/wlr_buffer.h"
         "wlr/util/box.h" "wlr/util/log.h")

HDR
scripts/gen-grovel-constants.sh < src/grovel-constants.txt
} > src/grovel.lisp
