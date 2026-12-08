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

/* Memory management */
void ms_string_free(char *ptr);

/* Stage Layout & Geometry */
MsStageLayout ms_layout_compute(MsRect visible, uint8_t has_right_drawer);
MsStageLayout ms_layout_compute_top_down(MsRect visible, uint8_t has_right_drawer);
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

/* Windows DWM Invisible Shadow-Border Compensation */
MsDwmInsets ms_dwm_insets(MsRect outer_rect, MsRect visible_rect);
MsRect ms_dwm_compensate_target(MsRect desired_visible, MsDwmInsets insets);
MsRect ms_dwm_visible_from_outer(MsRect outer_rect, MsDwmInsets insets);

/* Transcript & Date Fast Utilities */
char *ms_stable_hash_hex(const char *input);
double ms_parse_iso8601(const char *input);

/* JSON Bridges (caller frees non-NULL return value with ms_string_free) */
char *ms_entity_merge_json(const char *input_json);
char *ms_quota_parse_magpie_json(const uint8_t *data, size_t len);
char *ms_quota_parse_drop_json(
    const uint8_t *data,
    size_t len,
    double fallback_updated_at,
    const char *file_name);
char *ms_ribbon_reorder_json(const char *input_json);
char *ms_focus_rail_order_json(const char *input_json);

#ifdef __cplusplus
}
#endif

#endif /* MACSTAGE_CORE_H */
