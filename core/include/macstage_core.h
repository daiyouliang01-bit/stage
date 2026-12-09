#ifndef MACSTAGE_CORE_H
#define MACSTAGE_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MsPoint {
  double x;
  double y;
} MsPoint;

typedef struct MsRect {
  double x;
  double y;
  double width;
  double height;
} MsRect;

typedef struct MsDwmInsets {
  double left;
  double top;
  double right;
  double bottom;
} MsDwmInsets;

typedef struct MsStageLayout {
  MsRect top_bar;
  MsRect left_rail;
  MsRect right_drawer;
  MsRect ribbon_scroll_bar;
  MsRect stage_slot;
  uint8_t shows_left_rail;
  uint8_t shows_right_drawer;
  uint8_t shows_ribbon_scroll_bar;
} MsStageLayout;

typedef struct MsWindowCapabilities {
  uint8_t resizable_w;
  uint8_t resizable_h;
  uint8_t converged;
  uint8_t access_denied;
  uint32_t consecutive_mismatches;
  uint32_t observation_count;
  double min_w;
  double min_h;
  double max_w;
  double max_h;
  double fixed_w;
  double fixed_h;
  double aspect_ratio;
  double grid_step_w;
  double grid_step_h;
  double grid_base_w;
  double grid_base_h;
  double settle_tolerance;
} MsWindowCapabilities;

typedef struct MsResizableHint {
  int8_t resizable_w;
  int8_t resizable_h;
  uint8_t access_denied;
  double min_w;
  double min_h;
  double max_w;
  double max_h;
} MsResizableHint;

typedef struct MsMarqueeFrame {
  uint8_t should_scroll;
  double cycle_width;
  double primary_offset;
  double primary_x;
  double secondary_x;
  uint32_t repeat_count;
} MsMarqueeFrame;

typedef struct MsTopBarPartition {
  MsRect bounds;
  double left_info_x;
  MsRect left_info_rect;
  MsRect center_rect;
  uint8_t has_quota_rect;
  MsRect quota_rect;
  uint8_t has_marquee_rect;
  MsRect marquee_rect;
  double right_group_x;
  double right_group_width;
  MsRect right_group_rect;
  MsRect contextual_actions_rect;
  double utility_x;
  double utility_width;
  MsRect utility_rect;
  MsRect workspace_dock_rect;
  uint8_t utility_in_right_group;
  uint8_t is_compact;
  uint8_t density; /* 0 = Regular, 1 = Compact, 2 = UltraCompact */
} MsTopBarPartition;

typedef struct MsBottomRailPartition {
  MsRect bounds;
  double total_width;
  double height;
  double pad_x;
  double item_spacing;
  double switcher_x;
  double switcher_width;
  MsRect switcher_rect;
  double app_track_x;
  double app_track_width;
  MsRect app_track_rect;
  uint32_t max_inline_dock_count;
  double dock_cluster_width;
  uint8_t show_slider_track;
  double slider_width;
  uint8_t show_return_front_button;
  double fixed_chrome_width;
} MsBottomRailPartition;

/* Memory management */
void ms_string_free(char *ptr);

/* Stage Layout & Geometry */
double ms_layout_effective_top_bar_height(uint8_t show_quota, uint8_t show_marquee);
MsStageLayout ms_layout_compute(MsRect visible, uint8_t has_right_drawer);
MsStageLayout ms_layout_compute_with_top_bar(
    MsRect visible,
    uint8_t has_right_drawer,
    double top_bar_height);
MsStageLayout ms_layout_compute_top_down(MsRect visible, uint8_t has_right_drawer);
MsStageLayout ms_layout_compute_top_down_with_top_bar(
    MsRect visible,
    uint8_t has_right_drawer,
    double top_bar_height);
MsRect ms_layout_clamp_popup(MsRect rect, MsRect safe_rect, MsRect stage_bounds);
int32_t ms_layout_fit_ribbon_columns(
    MsRect slot,
    const double *min_widths,
    size_t count,
    double min_column_width,
    MsRect *out_rects,
    size_t out_capacity);
MsRect ms_layout_flip_y(MsRect rect, double main_screen_height);
MsRect ms_layout_logical_to_physical(MsRect rect, double dpi_scale);
MsRect ms_layout_physical_to_logical(MsRect rect, double dpi_scale);
uint8_t ms_layout_is_foreign_in_stage(MsRect window_rect, MsRect stage_bounds);
uint8_t ms_layout_is_cross_display_move(
    uint32_t from_display_id,
    uint32_t to_display_id,
    MsPoint from_center,
    MsPoint to_center);

/* Universal Stranger-App Capability Learner & Adaptive Tiler */
MsWindowCapabilities ms_capability_default(void);
MsRect ms_capability_fit_in_slot(MsRect slot, const MsWindowCapabilities *caps);
int32_t ms_capability_observe_frame(
    MsWindowCapabilities *caps,
    MsRect requested,
    MsRect actual,
    MsResizableHint hint);
int32_t ms_capability_classify_role(
    uint8_t is_main_candidate,
    uint8_t has_owner,
    uint8_t is_dialog_or_floating,
    uint8_t is_sheet,
    MsRect rect,
    uint8_t has_parent,
    MsRect parent_rect);
char *ms_capability_plan_columns_json(const char *input_json);

/* Windows DWM Invisible Shadow-Border Compensation */
MsDwmInsets ms_dwm_insets(MsRect outer_rect, MsRect visible_rect);
MsRect ms_dwm_compensate_target(MsRect desired_visible, MsDwmInsets insets);
MsRect ms_dwm_visible_from_outer(MsRect outer_rect, MsDwmInsets insets);

/* Transcript & Date Fast Utilities */
char *ms_stable_hash_hex(const char *input);
double ms_parse_iso8601(const char *input);

/* Universal Marquee Track Math & Activity Signal Bridges */
MsMarqueeFrame ms_marquee_compute_frame(
    double viewport_width,
    double content_width,
    double gap,
    double elapsed_seconds,
    double speed_px_per_sec);
double ms_marquee_advance_phase(
    double prev_offset,
    double dt_seconds,
    double speed_px_per_sec,
    double new_cycle_width);
double ms_marquee_hit_test_x(double tap_x, MsMarqueeFrame frame);
char *ms_feed_extract_title_json(
    const char *prev_title,
    const char *curr_title,
    const char *badge_label,
    double progress_pct,
    uint8_t is_busy);
char *ms_feed_fair_ticker_json(const char *input_json);

/* JSON Bridges (caller frees non-NULL return value with ms_string_free) */
char *ms_entity_merge_json(const char *input_json);
char *ms_quota_parse_magpie_json(const uint8_t *data, size_t len);
char *ms_quota_parse_drop_json(
    const uint8_t *data,
    size_t len,
    double fallback_updated_at,
    const char *file_name);
char *ms_quota_parse_universal_json(
    const uint8_t *data,
    size_t len,
    double fallback_updated_at,
    const char *file_name);
char *ms_quota_match_entity_json(const char *input_json);
char *ms_ribbon_reorder_json(const char *input_json);
char *ms_focus_rail_order_json(const char *input_json);

/* Round 3: 6pt Column Gutter, 4pt Drawer Gap, Right-Grouped 44pt Top Bar & 1000x Adaptation */
double ms_layout_column_gap(void);
double ms_layout_drawer_gap(void);
MsRect ms_layout_logical_to_physical_rounded(
    MsRect rect,
    double origin_phys_x,
    double origin_phys_y,
    double scale_x,
    double scale_y);
MsTopBarPartition ms_layout_top_bar_partition(
    double bar_width,
    uint8_t show_quota,
    uint8_t show_marquee,
    uint8_t is_stage_mode,
    uint8_t has_multi_display,
    uint8_t quota_is_empty);
int32_t ms_capability_window_prep_action(
    uint8_t is_minimized,
    uint8_t is_hidden,
    uint8_t is_native_fullscreen,
    uint8_t is_utility_palette,
    uint8_t is_maximized);
char *ms_capability_plan_waves_json(const char *input_json);
char *ms_capability_neighbor_prewarm_json(const char *input_json);
char *ms_capability_classify_foreground_json(const char *input_json);
char *ms_capability_store_sanitize_json(
    const uint8_t *data,
    size_t len,
    double now,
    double ttl_seconds,
    size_t max_entries);

/* Round 4: 44pt Top/Bottom Symmetry, Widened Monotonic Bottom Rail & BUG-101 Live-Size Self-Heal */
double ms_layout_ribbon_scroll_bar_height(void);
MsBottomRailPartition ms_layout_bottom_rail_partition(
    double total_width,
    uint8_t dock_enabled,
    size_t max_inline_dock_apps,
    uint8_t has_scroll_range,
    uint8_t has_return_front);
MsWindowCapabilities ms_capability_reconcile_live_size(
    const MsWindowCapabilities *caps,
    double live_w,
    double live_h);

/* Round 5: 5-Class Smart Window Classifier, Media Lightbox Clamping, Z-Order & NotificationInbox */
MsRect ms_layout_clamp_media_lightbox(MsRect rect, MsRect safe_rect);
int32_t ms_capability_pre_classify_json(const char *input_json);
int32_t ms_capability_classify_class_json(const char *input_json);
char *ms_capability_backdrop_z_order_json(const char *input_json);
char *ms_feed_notification_inbox_ingest_json(const char *input_json);

/* Round 6: Zero-Flicker Monotonic Backdrop Policy, Panel Fade Guard, Same-PID Shield & Snapshot Cache */
typedef struct MsBackdropTransitionAction {
  int32_t kind; /* 0 = KeepCurrent, 1 = AnchorBelowWindow, 2 = OrderBackSafely, 3 = DeferUntilTargetsRaised */
  uint64_t window_id;
} MsBackdropTransitionAction;

MsBackdropTransitionAction ms_layout_monotonic_backdrop_action(
    uint8_t stage_active,
    uint8_t has_surviving_targets,
    uint8_t has_pending_adopted_targets,
    uint8_t targets_raised,
    uint64_t lowest_visible_anchor_wid,
    uint64_t current_anchor_wid,
    uint8_t backdrop_currently_visible,
    uint8_t backdrop_above_any_target,
    uint8_t has_foreign_above_backdrop);
uint8_t ms_layout_panel_fade_can_hide(uint64_t fade_gen, uint64_t show_gen);
uint8_t ms_capability_is_untracked_same_pid_new_window(
    uint64_t foreground_wid,
    uint32_t foreground_pid,
    const uint64_t *visible_tiled_wids,
    size_t visible_tiled_wids_len,
    const uint32_t *visible_tiled_pids,
    size_t visible_tiled_pids_len,
    int32_t window_class_code);
uint8_t ms_capability_snapshot_cache_is_valid(double cached_at, double now, double ttl_secs);

#ifdef __cplusplus
}
#endif

#endif /* MACSTAGE_CORE_H */
