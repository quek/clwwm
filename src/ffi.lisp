;;;; libwayland-server / wlroots / xkbcommon への薄い CFFI 宣言
(in-package #:clwwm)

(cffi:define-foreign-library libwayland-server (:unix "libwayland-server.so"))
(cffi:define-foreign-library libwlroots (:unix "libwlroots-0.19.so"))
(cffi:define-foreign-library libxkbcommon (:unix "libxkbcommon.so"))
(cffi:use-foreign-library libwayland-server)
(cffi:use-foreign-library libwlroots)
(cffi:use-foreign-library libxkbcommon)

(defmacro defwl (c-name lisp-name ret &rest args)
  `(cffi:defcfun (,c-name ,lisp-name) ,ret ,@args))

;;; ---- libwayland-server
(defwl "wl_display_create" wl-display-create :pointer)
(defwl "wl_display_destroy" wl-display-destroy :void (d :pointer))
(defwl "wl_display_run" wl-display-run :void (d :pointer))
(defwl "wl_display_terminate" wl-display-terminate :void (d :pointer))
(defwl "wl_display_get_event_loop" wl-display-get-event-loop :pointer (d :pointer))
(defwl "wl_display_add_socket_auto" wl-display-add-socket-auto :string (d :pointer))
(defwl "wl_display_destroy_clients" wl-display-destroy-clients :void (d :pointer))
(defwl "wl_list_insert" wl-list-insert :void (list :pointer) (elm :pointer))
(defwl "wl_list_remove" wl-list-remove :void (elm :pointer))
(defwl "wl_event_loop_add_timer" wl-event-loop-add-timer :pointer
  (loop :pointer) (fn :pointer) (data :pointer))
(defwl "wl_event_source_timer_update" wl-event-source-timer-update :int
  (source :pointer) (ms :int))
(defwl "wl_event_source_remove" wl-event-source-remove :int (source :pointer))

;;; ---- xkbcommon
(defwl "xkb_context_new" xkb-context-new :pointer (flags :int))
(defwl "xkb_keymap_new_from_names" xkb-keymap-new-from-names :pointer
  (ctx :pointer) (names :pointer) (flags :int))
(defwl "xkb_keymap_unref" xkb-keymap-unref :void (km :pointer))
(defwl "xkb_keymap_key_get_syms_by_level" xkb-keymap-key-get-syms-by-level :int
  (km :pointer) (key :uint32) (layout :uint32) (level :uint32) (syms-out :pointer))
(defwl "xkb_state_key_get_layout" xkb-state-key-get-layout :uint32 (st :pointer) (key :uint32))
(defwl "xkb_keysym_from_name" xkb-keysym-from-name :uint32 (name :string) (flags :int))
(defwl "xkb_keysym_to_lower" xkb-keysym-to-lower :uint32 (sym :uint32))

;;; ---- wlroots: backend / render / output
(defwl "wlr_log_init" wlr-log-init :void (verbosity :int) (callback :pointer))
(defwl "wlr_backend_autocreate" wlr-backend-autocreate :pointer (loop :pointer) (session :pointer))
(defwl "wlr_backend_start" wlr-backend-start :bool (b :pointer))
(defwl "wlr_backend_destroy" wlr-backend-destroy :void (b :pointer))
(defwl "wlr_session_change_vt" wlr-session-change-vt :bool (s :pointer) (vt :uint))
(defwl "wlr_renderer_autocreate" wlr-renderer-autocreate :pointer (b :pointer))
(defwl "wlr_renderer_init_wl_display" wlr-renderer-init-wl-display :bool (r :pointer) (d :pointer))
(defwl "wlr_allocator_autocreate" wlr-allocator-autocreate :pointer (b :pointer) (r :pointer))
(defwl "wlr_output_layout_create" wlr-output-layout-create :pointer (d :pointer))
(defwl "wlr_output_layout_add_auto" wlr-output-layout-add-auto :pointer (l :pointer) (o :pointer))
(defwl "wlr_output_layout_get_box" wlr-output-layout-get-box :void
  (l :pointer) (ref :pointer) (box :pointer))
(defwl "wlr_output_init_render" wlr-output-init-render :bool (o :pointer) (a :pointer) (r :pointer))
(defwl "wlr_output_preferred_mode" wlr-output-preferred-mode :pointer (o :pointer))
(defwl "wlr_output_state_init" wlr-output-state-init :void (s :pointer))
(defwl "wlr_output_state_finish" wlr-output-state-finish :void (s :pointer))
(defwl "wlr_output_state_set_enabled" wlr-output-state-set-enabled :void (s :pointer) (e :bool))
(defwl "wlr_output_state_set_mode" wlr-output-state-set-mode :void (s :pointer) (m :pointer))
(defwl "wlr_output_commit_state" wlr-output-commit-state :bool (o :pointer) (s :pointer))

;;; ---- wlroots: protocol globals
(defwl "wlr_compositor_create" wlr-compositor-create :pointer (d :pointer) (version :uint32) (r :pointer))
(defwl "wlr_subcompositor_create" wlr-subcompositor-create :pointer (d :pointer))
(defwl "wlr_data_device_manager_create" wlr-data-device-manager-create :pointer (d :pointer))
(defwl "wlr_primary_selection_v1_device_manager_create" wlr-primary-selection-v1-device-manager-create
  :pointer (d :pointer))
(defwl "wlr_viewporter_create" wlr-viewporter-create :pointer (d :pointer))
(defwl "wlr_single_pixel_buffer_manager_v1_create" wlr-single-pixel-buffer-manager-v1-create
  :pointer (d :pointer))
(defwl "wlr_screencopy_manager_v1_create" wlr-screencopy-manager-v1-create :pointer (d :pointer))
(defwl "wlr_xdg_shell_create" wlr-xdg-shell-create :pointer (d :pointer) (version :uint32))
(defwl "wlr_xdg_decoration_manager_v1_create" wlr-xdg-decoration-manager-v1-create :pointer (d :pointer))
(defwl "wlr_xdg_toplevel_decoration_v1_set_mode" wlr-xdg-toplevel-decoration-v1-set-mode
  :uint32 (d :pointer) (mode :int))

;;; ---- wlroots: scene
(defwl "wlr_scene_create" wlr-scene-create :pointer)
(defwl "wlr_scene_attach_output_layout" wlr-scene-attach-output-layout :pointer (s :pointer) (l :pointer))
(defwl "wlr_scene_output_create" wlr-scene-output-create :pointer (s :pointer) (o :pointer))
(defwl "wlr_scene_output_layout_add_output" wlr-scene-output-layout-add-output :void
  (sol :pointer) (lo :pointer) (so :pointer))
(defwl "wlr_scene_output_commit" wlr-scene-output-commit :bool (so :pointer) (opts :pointer))
(defwl "wlr_scene_output_send_frame_done" wlr-scene-output-send-frame-done :void (so :pointer) (now :pointer))
(defwl "wlr_scene_tree_create" wlr-scene-tree-create :pointer (parent :pointer))
(defwl "wlr_scene_rect_create" wlr-scene-rect-create :pointer
  (parent :pointer) (w :int) (h :int) (color :pointer))
(defwl "wlr_scene_rect_set_size" wlr-scene-rect-set-size :void (r :pointer) (w :int) (h :int))
(defwl "wlr_scene_rect_set_color" wlr-scene-rect-set-color :void (r :pointer) (color :pointer))
(defwl "wlr_scene_node_coords" wlr-scene-node-coords :bool (n :pointer) (lx :pointer) (ly :pointer))
(defwl "wlr_scene_node_set_position" wlr-scene-node-set-position :void (n :pointer) (x :int) (y :int))
(defwl "wlr_scene_node_set_enabled" wlr-scene-node-set-enabled :void (n :pointer) (e :bool))
(defwl "wlr_scene_node_raise_to_top" wlr-scene-node-raise-to-top :void (n :pointer))
(defwl "wlr_scene_node_destroy" wlr-scene-node-destroy :void (n :pointer))
(defwl "wlr_scene_node_at" wlr-scene-node-at :pointer
  (n :pointer) (lx :double) (ly :double) (nx :pointer) (ny :pointer))
(defwl "wlr_scene_buffer_from_node" wlr-scene-buffer-from-node :pointer (n :pointer))
(defwl "wlr_scene_surface_try_from_buffer" wlr-scene-surface-try-from-buffer :pointer (b :pointer))
(defwl "wlr_scene_xdg_surface_create" wlr-scene-xdg-surface-create :pointer (parent :pointer) (xdg :pointer))

;;; ---- wlroots: xdg-shell
(defwl "wlr_xdg_toplevel_set_size" wlr-xdg-toplevel-set-size :uint32 (tl :pointer) (w :int32) (h :int32))
(defwl "wlr_xdg_toplevel_set_activated" wlr-xdg-toplevel-set-activated :uint32 (tl :pointer) (a :bool))
(defwl "wlr_xdg_toplevel_set_fullscreen" wlr-xdg-toplevel-set-fullscreen :uint32 (tl :pointer) (f :bool))
(defwl "wlr_xdg_toplevel_send_close" wlr-xdg-toplevel-send-close :void (tl :pointer))
(defwl "wlr_xdg_surface_schedule_configure" wlr-xdg-surface-schedule-configure :uint32 (s :pointer))
(defwl "wlr_xdg_surface_try_from_wlr_surface" wlr-xdg-surface-try-from-wlr-surface :pointer (s :pointer))
(defwl "wlr_xdg_popup_unconstrain_from_box" wlr-xdg-popup-unconstrain-from-box :void
  (p :pointer) (box :pointer))

;;; ---- wlroots: input
(defwl "wlr_cursor_create" wlr-cursor-create :pointer)
(defwl "wlr_cursor_attach_output_layout" wlr-cursor-attach-output-layout :void (c :pointer) (l :pointer))
(defwl "wlr_cursor_attach_input_device" wlr-cursor-attach-input-device :void (c :pointer) (d :pointer))
(defwl "wlr_cursor_move" wlr-cursor-move :void (c :pointer) (d :pointer) (dx :double) (dy :double))
(defwl "wlr_cursor_warp_absolute" wlr-cursor-warp-absolute :void
  (c :pointer) (d :pointer) (x :double) (y :double))
(defwl "wlr_cursor_set_xcursor" wlr-cursor-set-xcursor :void (c :pointer) (m :pointer) (name :string))
(defwl "wlr_cursor_set_surface" wlr-cursor-set-surface :void
  (c :pointer) (s :pointer) (hx :int32) (hy :int32))
(defwl "wlr_xcursor_manager_create" wlr-xcursor-manager-create :pointer (name :pointer) (size :uint32))
(defwl "wlr_keyboard_set_keymap" wlr-keyboard-set-keymap :bool (kb :pointer) (km :pointer))
(defwl "wlr_keyboard_set_repeat_info" wlr-keyboard-set-repeat-info :void
  (kb :pointer) (rate :int32) (delay :int32))
(defwl "wlr_keyboard_get_modifiers" wlr-keyboard-get-modifiers :uint32 (kb :pointer))

(defwl "wlr_seat_create" wlr-seat-create :pointer (d :pointer) (name :string))
(defwl "wlr_seat_set_capabilities" wlr-seat-set-capabilities :void (s :pointer) (caps :uint32))
(defwl "wlr_seat_set_keyboard" wlr-seat-set-keyboard :void (s :pointer) (kb :pointer))
(defwl "wlr_seat_get_keyboard" wlr-seat-get-keyboard :pointer (s :pointer))
(defwl "wlr_seat_keyboard_notify_key" wlr-seat-keyboard-notify-key :void
  (s :pointer) (time :uint32) (key :uint32) (state :uint32))
(defwl "wlr_seat_keyboard_notify_modifiers" wlr-seat-keyboard-notify-modifiers :void
  (s :pointer) (mods :pointer))
(defwl "wlr_seat_keyboard_notify_enter" wlr-seat-keyboard-notify-enter :void
  (s :pointer) (surface :pointer) (keycodes :pointer) (n :size) (mods :pointer))
(defwl "wlr_seat_keyboard_notify_clear_focus" wlr-seat-keyboard-notify-clear-focus :void (s :pointer))
(defwl "wlr_seat_pointer_notify_enter" wlr-seat-pointer-notify-enter :void
  (s :pointer) (surface :pointer) (sx :double) (sy :double))
(defwl "wlr_seat_pointer_notify_clear_focus" wlr-seat-pointer-notify-clear-focus :void (s :pointer))
(defwl "wlr_seat_pointer_notify_motion" wlr-seat-pointer-notify-motion :void
  (s :pointer) (time :uint32) (sx :double) (sy :double))
(defwl "wlr_seat_pointer_notify_button" wlr-seat-pointer-notify-button :uint32
  (s :pointer) (time :uint32) (button :uint32) (state :uint32))
(defwl "wlr_seat_pointer_notify_axis" wlr-seat-pointer-notify-axis :void
  (s :pointer) (time :uint32) (orientation :int) (value :double)
  (discrete :int32) (source :int) (relative-direction :int))
(defwl "wlr_seat_pointer_notify_frame" wlr-seat-pointer-notify-frame :void (s :pointer))
(defwl "wlr_seat_set_selection" wlr-seat-set-selection :void (s :pointer) (source :pointer) (serial :uint32))
(defwl "wlr_seat_set_primary_selection" wlr-seat-set-primary-selection :void
  (s :pointer) (source :pointer) (serial :uint32))

(defun clock-monotonic-timespec (ts)
  "TS (struct timespec*) に CLOCK_MONOTONIC の現在時刻を書き込む。"
  (cffi:foreign-funcall "clock_gettime" :int 1 :pointer ts :int))

;;; ---- wlroots: 追加のプロトコル
(defwl "wlr_xdg_output_manager_v1_create" wlr-xdg-output-manager-v1-create :pointer
  (d :pointer) (layout :pointer))
(defwl "wlr_data_control_manager_v1_create" wlr-data-control-manager-v1-create :pointer (d :pointer))
(defwl "wlr_virtual_keyboard_manager_v1_create" wlr-virtual-keyboard-manager-v1-create :pointer (d :pointer))
(defwl "wlr_virtual_pointer_manager_v1_create" wlr-virtual-pointer-manager-v1-create :pointer (d :pointer))

;;; ---- wlroots: layer-shell
(defwl "wlr_layer_shell_v1_create" wlr-layer-shell-v1-create :pointer (d :pointer) (version :uint32))
(defwl "wlr_layer_surface_v1_destroy" wlr-layer-surface-v1-destroy :void (ls :pointer))
(defwl "wlr_scene_layer_surface_v1_create" wlr-scene-layer-surface-v1-create :pointer
  (parent :pointer) (ls :pointer))
(defwl "wlr_scene_layer_surface_v1_configure" wlr-scene-layer-surface-v1-configure :void
  (sls :pointer) (full :pointer) (usable :pointer))

;;; ---- wlroots: drag & drop / cursor shape
(defwl "wlr_seat_validate_pointer_grab_serial" wlr-seat-validate-pointer-grab-serial :bool
  (s :pointer) (origin :pointer) (serial :uint32))
(defwl "wlr_seat_start_pointer_drag" wlr-seat-start-pointer-drag :void
  (s :pointer) (drag :pointer) (serial :uint32))
(defwl "wlr_data_source_destroy" wlr-data-source-destroy :void (source :pointer))
(defwl "wlr_scene_drag_icon_create" wlr-scene-drag-icon-create :pointer (parent :pointer) (icon :pointer))
(defwl "wlr_cursor_shape_manager_v1_create" wlr-cursor-shape-manager-v1-create :pointer
  (d :pointer) (version :uint32))
(defwl "wlr_cursor_shape_v1_name" wlr-cursor-shape-v1-name :string (shape :int))
