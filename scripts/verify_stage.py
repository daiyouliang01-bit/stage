#!/usr/bin/env python3
"""MacStage 通用端到端层级、6pt 栏缝、右侧顶栏、自动收编与陌生 App 实机验证（BUG-072 / BUG-094）。

通过 /tmp/macstage-* 触发文件驱动开发构建（MACSTAGE_DEBUG_HARNESS）切换模式与应用，
读取 /tmp/macstage-verify-state.json 里的 onScreenGeometry（来自 CGWindowListCopyWindowInfo）做断言。
不调用 screencapture（会触发 TCC 弹窗，见 docs/decisions/0002）。

用法：
  python3 scripts/verify_stage.py [--shots DIR] [--stranger-apps] [--max-apps N] [--skip-auto-adopt]
前提：MacStage 已用 ./scripts/build.sh（非 --release）启动；本机有至少 1 个（推荐 >= 2 个）已开窗应用。
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import time

STATE = "/tmp/macstage-verify-state.json"
SHOT = "/tmp/macstage-ui-verify.jpg"
VALID_TOP_BAR_HEIGHTS = {44}
EXPECTED_COLUMN_GAP_PT = 6
MIN_VISUAL_COLUMN_GAP_PT = 4  # 允许 WindowServer/AX 整数取整 ±2pt，严格 > 0
EXPECTED_DRAWER_GAP_PT = 4


def trigger(name, content="", wait_consumed=True, timeout=3.0):
    path = f"/tmp/macstage-{name}"
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(content)
    os.replace(tmp, path)  # 原子写，避免应用读到空文件
    if wait_consumed and name != "dump-request":
        t0 = time.time()
        while os.path.exists(path) and time.time() - t0 < timeout:
            time.sleep(0.03)


def dump(label, shots_dir, lite=False):
    if os.path.exists(STATE):
        os.remove(STATE)
    trigger("dump-request", "lite" if lite else "")
    for _ in range(80):  # 空间模式首次自检截图冷启动可能 > 5s
        time.sleep(0.10)
        if os.path.exists(STATE) and os.path.getsize(STATE) > 10:
            break
    else:
        raise SystemExit("未收到状态快照：确认 MacStage 正在运行且为开发构建")
    time.sleep(0.08)
    with open(STATE) as f:
        data = json.load(f)
    if shots_dir and not lite and os.path.exists(SHOT):
        shutil.copy(SHOT, os.path.join(shots_dir, f"{label}.jpg"))
    return data


def layer(d, n):
    return [g for g in d.get("onScreenGeometry", []) if g.get("layer") == n]


def has_transition_veil(d):
    return any(
        g.get("owner") == "MacStage" and g.get("width", 0) > 600 and g.get("height", 0) > 200
        for g in layer(d, 3)
    )


def build_entity_names(d):
    """动态从状态快照提取 entityId -> 展示名称，零个人硬编码。"""
    names = {}
    for card in d.get("spatialCards", []):
        cid = card.get("id")
        if cid:
            names[cid] = card.get("name") or cid
    return names


def owner_matches(actual_owner, expected_name):
    if not expected_name or expected_name == "?":
        return bool(actual_owner and actual_owner != "MacStage")
    if isinstance(expected_name, (list, tuple, set)):
        return any(owner_matches(actual_owner, candidate) for candidate in expected_name)
    if actual_owner == expected_name:
        return True
    al, el = (actual_owner or "").lower(), expected_name.lower()
    return al == el or (len(el) >= 3 and (el in al or al in el))


def find_top_bar_panel(d):
    tops = [
        g for g in layer(d, 3)
        if g.get("owner") == "MacStage" and g.get("width", 0) > 600 and g.get("height") in VALID_TOP_BAR_HEIGHTS
    ]
    return tops[0] if tops else None


def find_bottom_bar_panel(d):
    bars = [
        g for g in layer(d, 3)
        if g.get("owner") == "MacStage" and g.get("width", 0) > 600 and g.get("height") == 40
    ]
    return bars[0] if bars else None


def find_right_drawer_panel(d):
    drawers = [
        g for g in layer(d, 3)
        if g.get("owner") == "MacStage" and 200 <= g.get("width", 0) <= 340 and g.get("height", 0) > 200
    ]
    return drawers[0] if drawers else None


def check_round3_telemetry_and_topbar(label, d, expect_drawer_gap=False):
    """校验 Round 3 统一 44pt 右侧聚合顶栏、外缘 0pt 贴边、6pt 栏缝与 4pt 抽屉缝遥测（BUG-082 / BUG-084 / BUG-094）。"""
    col_gap = d.get("columnGap", d.get("columnGapPt"))
    if col_gap is not None:
        assert abs(float(col_gap) - EXPECTED_COLUMN_GAP_PT) <= 1e-6, (
            f"{label}: columnGap 应为 {EXPECTED_COLUMN_GAP_PT}pt，实际 {col_gap}"
        )
    drw_gap = d.get("drawerGap", d.get("drawerGapPt"))
    if drw_gap is not None:
        assert abs(float(drw_gap) - EXPECTED_DRAWER_GAP_PT) <= 1e-6, (
            f"{label}: drawerGap 应为 {EXPECTED_DRAWER_GAP_PT}pt，实际 {drw_gap}"
        )
    if "topBarModeSwitchInRightGroup" in d:
        assert d["topBarModeSwitchInRightGroup"] is True, (
            f"{label}: [空间|舞台] 模式切换器必须位于右侧聚合控制组内"
        )
    if "topBarHasHorizontalOverflow" in d:
        assert d["topBarHasHorizontalOverflow"] is False, (
            f"{label}: 顶栏检测到水平溢出裁切！"
        )

    top_bar = find_top_bar_panel(d)
    bot_bar = find_bottom_bar_panel(d)
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    if top_bar and bot_bar and slot[2] > 200:
        assert top_bar["height"] == 44, f"{label}: topPanel 高度应为 44pt，实际 {top_bar['height']}"
        assert abs(top_bar["x"] - bot_bar["x"]) <= 2 and abs(top_bar["width"] - bot_bar["width"]) <= 2, (
            f"{label}: 顶栏与底栏水平跨度不一致: top={top_bar} bot={bot_bar}"
        )
        # 外缘 outerPad == 0: 舞台槽左缘与顶栏左缘 0pt 贴齐（容忍 2pt 整数取整）
        assert abs(slot[0] - top_bar["x"]) <= 2, (
            f"{label}: 左外缘非 0pt 贴边: slot.x={slot[0]} vs topBar.x={top_bar['x']}"
        )
        # 顶栏底缘与槽位顶缘 0pt 贴齐（barGap == 0）
        top_seam = slot[1] - (top_bar["y"] + top_bar["height"])
        assert abs(top_seam) <= 2, (
            f"{label}: 顶栏与舞台槽位非 0pt 贴合 (barGap={top_seam}): top={top_bar} slot={slot}"
        )
        # 底栏顶缘与槽位底缘 0pt 贴齐（barGap == 0）
        bot_seam = bot_bar["y"] - (slot[1] + slot[3])
        assert abs(bot_seam) <= 2, (
            f"{label}: 底栏与舞台槽位非 0pt 贴合 (barGap={bot_seam}): bot={bot_bar} slot={slot}"
        )
        drawer = find_right_drawer_panel(d)
        if drawer:
            # 1 栏右抽屉右缘贴屏幕右缘（0pt），左缘与 stageSlot 保持 drawerGap == 4pt
            right_edge_delta = abs((drawer["x"] + drawer["width"]) - (top_bar["x"] + top_bar["width"]))
            assert right_edge_delta <= 2, (
                f"{label}: 右抽屉未 0pt 贴齐右屏缘: drawer={drawer} topBar={top_bar}"
            )
            actual_drawer_gap = drawer["x"] - (slot[0] + slot[2])
            if expect_drawer_gap:
                assert 2 <= actual_drawer_gap <= 8, (
                    f"{label}: 1栏槽位与右抽屉视觉缝隙异常 (期望 4pt): actual={actual_drawer_gap}pt slot={slot} drawer={drawer}"
                )
        else:
            # 无右抽屉时，舞台槽右缘与顶栏右缘 0pt 贴齐（outerPad == 0）
            right_flush = abs((slot[0] + slot[2]) - (top_bar["x"] + top_bar["width"]))
            assert right_flush <= 2, (
                f"{label}: 无抽屉时舞台右外缘非 0pt 贴边: slot={slot} topBar={top_bar}"
            )


def window_fits_slot_universal(w0, slot):
    """通用陌生 App 槽位几何断言（INV-036）：
    1. 窗口必须严格落在 stageSlotQuartz 内（允许 8pt 阴影/边界容差）；
    2. 可缩放窗口贴合槽位（36pt 字符网格容差）；固定尺寸/固定宽度/等比锁窗口则在槽位内居中且绝不越界！
    """
    sx, sy, sw, sh = slot
    if sw <= 200 or sh <= 120:
        return True, ""
    wx, wy, ww, wh = w0["x"], w0["y"], w0["width"], w0["height"]
    if wx < sx - 12 or wy < sy - 12 or wx + ww > sx + sw + 12 or wy + wh > sy + sh + 12:
        return False, f"窗口越出舞台槽位: win=({wx},{wy} {ww}x{wh}) vs slot=({sx},{sy} {sw}x{sh})"
    dw, dh = abs(ww - sw), abs(wh - sh)
    if dw <= 36 and dh <= 36:
        dx, dy = abs(wx - sx), abs(wy - sy)
        if dx <= 28 and dy <= 28:
            return True, ""
        return False, f"可缩放窗口未对齐槽位原点: win=({wx},{wy}) vs slot=({sx},{sy})"
    # 固定尺寸 / 固定宽 / 等比锁陌生窗口：检查在槽位内居中（不偏贴一侧也不越界）
    left_margin = wx - sx
    right_margin = (sx + sw) - (wx + ww)
    top_margin = wy - sy
    bot_margin = (sy + sh) - (wy + wh)
    h_ok = (dw <= 36) or abs(left_margin - right_margin) <= 28
    v_ok = (dh <= 36) or abs(top_margin - bot_margin) <= 28
    if h_ok and v_ok:
        return True, ""
    return False, (
        f"受限陌生窗口未在槽位居中: win=({wx},{wy} {ww}x{wh}) slot=({sx},{sy} {sw}x{sh}) "
        f"margins=(L:{left_margin},R:{right_margin},T:{top_margin},B:{bot_margin})"
    )


def chrome_settled(d, expect_drawer_gap=False):
    """校验顶栏、底栏与右抽屉的入场滑入动画（0.22s animateIn）已完全落位，防止超快引擎切窗在动画中段误判 barGap（BUG-099c）。"""
    top_bar = find_top_bar_panel(d)
    bot_bar = find_bottom_bar_panel(d)
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    if slot[2] <= 200:
        return True
    if not top_bar or not bot_bar:
        return False
    if top_bar.get("height") not in VALID_TOP_BAR_HEIGHTS:
        return False
    if abs(top_bar["x"] - bot_bar["x"]) > 2 or abs(top_bar["width"] - bot_bar["width"]) > 2:
        return False
    if abs(slot[0] - top_bar["x"]) > 2:
        return False
    if abs(slot[1] - (top_bar["y"] + top_bar["height"])) > 2:
        return False
    if abs(bot_bar["y"] - (slot[1] + slot[3])) > 2:
        return False
    drawer = find_right_drawer_panel(d)
    if drawer:
        if abs((drawer["x"] + drawer["width"]) - (top_bar["x"] + top_bar["width"])) > 2:
            return False
        if expect_drawer_gap:
            actual_drawer_gap = drawer["x"] - (slot[0] + slot[2])
            if not (2 <= actual_drawer_gap <= 8):
                return False
    else:
        if abs((slot[0] + slot[2]) - (top_bar["x"] + top_bar["width"])) > 2:
            return False
    return True


def dump_until(label, shots_dir, expected_name, expected_eid=None, timeout=6.0, wait_geometry=True):
    """轮询直到目标窗口位于 L0[0]、背景窗紧随其后、过渡遮罩淡出、外框动画落位，且满足通用槽位几何收敛。"""
    t0 = time.time()
    while True:
        d = dump(label, shots_dir)
        l0 = layer(d, 0)
        eid_ok = (expected_eid is None) or (d.get("activeEntityId") == expected_eid)
        order_ok = len(l0) >= 2 and owner_matches(l0[0]["owner"], expected_name) and l0[1]["owner"] == "MacStage"
        geo_ok = True
        if order_ok and wait_geometry:
            slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
            geo_ok, _ = window_fits_slot_universal(l0[0], slot)
        if (
            eid_ok
            and order_ok
            and geo_ok
            and chrome_settled(d, expect_drawer_gap=True)
            and not has_transition_veil(d)
            and not d.get("foreignWindowsAboveBackdrop")
        ):
            break
        if time.time() - t0 > timeout:
            break
        time.sleep(0.25)
    d["_settleSeconds"] = round(time.time() - t0, 2)
    return d


def check_focus(label, d, expected_name, check_geometry=True):
    l0 = layer(d, 0)
    tops = [g for g in layer(d, 3) if g.get("width", 0) > 600]
    w0 = l0[0] if l0 else {}
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    l0_desc = [(g["owner"], g["wid"], "%d,%d %dx%d" % (g["x"], g["y"], g["width"], g["height"])) for g in l0[:2]]
    sw_ms = d.get("lastSwitchLatencyMs")
    sw_str = f" switch={sw_ms}ms" if sw_ms is not None else ""
    print(f"  {label}: L0={l0_desc} slot={slot} (就位 {d.get('_settleSeconds', '?')}s{sw_str})")
    print(f"      平铺耗时: {d.get('lastTileTiming', '')}")
    assert d.get("viewMode") == "stage", f"viewMode={d.get('viewMode')}"
    assert d.get("ribbonMaxColumns") == 1, f"期望 1 栏舞台，实际 maxCols={d.get('ribbonMaxColumns')}"
    assert d.get("ribbonEffectiveColumns") == 1, f"期望 effCols=1，实际 eff={d.get('ribbonEffectiveColumns')}"
    assert d.get("perimeterStageActive") is True, "环绕舞台未激活"
    assert d.get("activeStreamCount") == 0, f"采集流未关闭: {d.get('activeStreamCount')}"
    assert any(g.get("height") in VALID_TOP_BAR_HEIGHTS for g in tops), f"顶栏高度异常 (期望 {sorted(VALID_TOP_BAR_HEIGHTS)}): {tops}"
    bars = [g for g in layer(d, 3) if g.get("width", 0) > 600 and g.get("height") == 40]
    assert bars, f"1 栏舞台统一 40pt 底栏未显示: L3={layer(d, 3)}"
    assert not has_transition_veil(d), f"过渡毛玻璃遮罩未正常淡出: L3={layer(d, 3)}"
    assert len(l0) >= 2 and owner_matches(l0[0]["owner"], expected_name), f"L0[0] 应为 {expected_name}，实际 {l0[:2]}"
    assert l0[1]["owner"] == "MacStage", f"L0[1] 应为背景窗，实际 {l0[1]}"
    foreign = d.get("foreignWindowsAboveBackdrop") or []
    assert not foreign, f"背景窗之上露出外部窗口: {foreign}"
    check_round3_telemetry_and_topbar(label, d, expect_drawer_gap=True)
    if check_geometry and slot[2] > 200:
        ok, msg = window_fits_slot_universal(w0, slot)
        assert ok, msg
        drawer = find_right_drawer_panel(d)
        if drawer:
            assert w0["x"] + w0["width"] <= drawer["x"] + 2, (
                f"{label}: 1栏窗口侵占右抽屉: winMaxX={w0['x']+w0['width']} > drawerX={drawer['x']}"
            )


def ribbon_settled(d, min_cols=1, expect_max_cols=None, require_effective=True):
    if expect_max_cols is not None and d.get("ribbonMaxColumns") != expect_max_cols:
        return False
    l0 = layer(d, 0)
    bd = next((i for i, g in enumerate(l0) if g["owner"] == "MacStage"), -1)
    eff = d.get("ribbonEffectiveColumns")
    if require_effective and eff is not None and bd != eff:
        return False
    if expect_max_cols is not None and bd > expect_max_cols:
        return False
    if bd < min_cols:
        return False
    cols = sorted(l0[:bd], key=lambda g: g["x"])
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    slot_w, slot_h = slot[2], slot[3]
    if bd >= 2:
        # Round 3 (INV-045 / BUG-084): 严格校验 6pt 视觉栏缝（允许整数取整 >= 4pt，严禁 0pt 紧贴或重叠）
        if any(b["x"] - (a["x"] + a["width"]) < MIN_VISUAL_COLUMN_GAP_PT for a, b in zip(cols, cols[1:])):
            return False
    if bd >= 1 and slot_w > 0:
        if cols[0]["x"] < slot[0] - 12 or cols[-1]["x"] + cols[-1]["width"] > slot[0] + slot_w + 12:
            return False
        col_cap_w = (slot_w - EXPECTED_COLUMN_GAP_PT * max(0, bd - 1)) / float(bd)
        if any(c["width"] > col_cap_w + 24 for c in cols):
            return False
        if slot_h > 0 and any(c["height"] > slot_h + 12 for c in cols):
            return False
    if d.get("foreignWindowsAboveBackdrop"):
        return False
    if has_transition_veil(d):
        return False
    if not chrome_settled(d, expect_drawer_gap=(d.get("ribbonMaxColumns") == 1)):
        return False
    return True


def dump_ribbon(label, shots_dir, min_cols=1, expect_max_cols=None, timeout=12.0):
    """连排可能先按等分排一次、学习能力或异步收敛后再就位，轮询到目标栏数、6pt 栏缝且严格零重叠或超时。"""
    t0 = time.time()
    while time.time() - t0 < timeout:
        if os.path.exists(STATE):
            os.remove(STATE)
        trigger("dump-request", "lite")
        for _ in range(40):
            time.sleep(0.05)
            if os.path.exists(STATE) and os.path.getsize(STATE) > 10:
                break
        try:
            with open(STATE) as f:
                if ribbon_settled(json.load(f), min_cols=min_cols, expect_max_cols=expect_max_cols):
                    break
        except (OSError, json.JSONDecodeError):
            pass
        time.sleep(0.25)
    return dump(label, shots_dir)


def check_ribbon(label, d, min_above, latency_samples=None):
    l0 = layer(d, 0)
    bd = next((i for i, g in enumerate(l0) if g["owner"] == "MacStage"), -1)
    cols = sorted(l0[:max(0, bd)], key=lambda g: g["x"])
    cols_desc = [(g["owner"], g["x"], g["width"], g["x"] + g["width"]) for g in cols]
    gutters = [b["x"] - (a["x"] + a["width"]) for a, b in zip(cols, cols[1:])]
    sw_ms = d.get("lastSwitchLatencyMs")
    if sw_ms is not None and latency_samples is not None and isinstance(sw_ms, (int, float)) and sw_ms >= 0:
        latency_samples.append(float(sw_ms))
    gutter_str = f" gutters={gutters}pt" if gutters else ""
    sw_str = f" switch={sw_ms}ms" if sw_ms is not None else ""
    print(f"  {label}: eff={d.get('ribbonEffectiveColumns')}/{d.get('ribbonMaxColumns')} off={d.get('ribbonOffset')} cols={cols_desc}{gutter_str}{sw_str}")
    assert d.get("viewMode") == "stage", f"viewMode={d.get('viewMode')}"
    eff = d.get("ribbonEffectiveColumns")
    assert bd >= min_above, f"背景窗之上应有 >= {min_above} 个窗口，实际 {bd}"
    if eff is not None:
        assert bd == eff, f"背景窗之上窗口数 {bd} != ribbonEffectiveColumns {eff} (L0={[g['owner'] for g in l0[:5]]})"
    check_round3_telemetry_and_topbar(label, d, expect_drawer_gap=False)
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    slot_w, slot_h = slot[2], slot[3]
    if bd >= 2:
        for a, b in zip(cols, cols[1:]):
            gap_ab = b["x"] - (a["x"] + a["width"])
            assert gap_ab >= MIN_VISUAL_COLUMN_GAP_PT, (
                f"Round 3 6pt 栏缝断言失败 (要求 >= {MIN_VISUAL_COLUMN_GAP_PT}pt, 目标 6pt): "
                f"{a['owner']}(maxX={a['x']+a['width']}) 与 {b['owner']}(x={b['x']}) 实际缝隙={gap_ab}pt"
            )
        if slot_w > 0:
            col_cap_w = (slot_w - EXPECTED_COLUMN_GAP_PT * (bd - 1)) / float(bd)
            for c in cols:
                assert c["width"] <= col_cap_w + 24, f"窗口宽度超出单栏配额: {c['owner']}({c['width']}) > {col_cap_w:.1f}"
        if slot_h > 0:
            for c in cols:
                assert c["height"] <= slot_h + 12, f"窗口高度超出舞台槽位: {c['owner']}({c['height']}) > {slot_h}"
    foreign = d.get("foreignWindowsAboveBackdrop") or []
    assert not foreign, f"背景窗之上露出外部窗口: {foreign}"
    if bd >= 1 and slot_w > 0:
        assert cols[0]["x"] >= slot[0] - 12 and cols[-1]["x"] + cols[-1]["width"] <= slot[0] + slot_w + 12, (
            f"连排窗口越界: cols={cols} slot={slot}"
        )
    bars = [g for g in layer(d, 3) if g.get("width", 0) > 600 and g.get("height") == 40]
    assert bars, f"连排底部滚动条（40pt）未显示: L3={layer(d, 3)}"
    assert not has_transition_veil(d), f"过渡毛玻璃遮罩未正常淡出: L3={layer(d, 3)}"
    frozen = list(d.get("ribbonFrozenIds") or [])
    scrollable = list(d.get("ribbonScrollableIds") or [])
    vis = list(d.get("ribbonIds") or [])
    disp = list(d.get("ribbonDisplayedIds") or [])
    off = int(d.get("ribbonOffset") or 0)
    if (frozen or scrollable) and vis:
        expect_vis = frozen + scrollable[off:off + max(0, len(vis) - len(frozen))]
        assert vis == expect_vis, f"滚动条切片与视口不一致: off={off} vis={vis} expect={expect_vis}"
        assert disp == vis, f"在屏窗口与视口不一致: disp={disp} vis={vis}"
        if eff is not None:
            assert len(disp) == eff, f"显示实体数 {len(disp)} != eff {eff}: disp={disp}"


def check_zero_oscillation(label, eid, expected_name):
    """验证受限/陌生窗口就位后 1.2s 内零跳动（无 0s->0.28s->1.1s 三段 ping-pong，BUG-053）。"""
    d_early = dump(f"{label}_t0", None, lite=True)
    l0_early = layer(d_early, 0)
    time.sleep(1.25)
    d_late = dump(f"{label}_t1", None, lite=True)
    l0_late = layer(d_late, 0)
    assert l0_early and l0_late, f"窗口状态缺失: early={l0_early} late={l0_late}"
    w_e, w_l = l0_early[0], l0_late[0]
    assert owner_matches(w_l["owner"], expected_name), f"1.25s 后前景窗口 drift: {w_l['owner']} != {expected_name}"
    dx = abs(w_l["x"] - w_e["x"])
    dy = abs(w_l["y"] - w_e["y"])
    dw = abs(w_l["width"] - w_e["width"])
    dh = abs(w_l["height"] - w_e["height"])
    print(f"      零振荡检验 ({expected_name}): Δ=({dx},{dy},{dw},{dh})")
    assert max(dx, dy, dw, dh) <= 8, (
        f"检测到窗口振荡跳动 ({eid}/{expected_name}): early={w_e} vs late={w_l}"
    )


def _is_process_running(bundle_id):
    res = subprocess.run(
        ["osascript", "-e", f'application id "{bundle_id}" is running'],
        capture_output=True, text=True, timeout=3,
    )
    return res.returncode == 0 and res.stdout.strip().lower() == "true"


def verify_external_launch_auto_adoption(shots_dir, before_snapshot):
    """实机验证外部新开陌生 App 自动收编（BUG-081 / BUG-083 / INV-051）：
    在 1 栏舞台聚焦其他 App 时，通过 macOS `open -b` 外部启动/激活陌生 App（优先 Calculator，备选 System Settings），
    验证 Stage 自动将其收编进活跃槽位，与右抽屉零重叠，且旧平铺 App 被确定性下沉至背景窗之后！
    """
    candidates = [
        ("com.apple.calculator", ["Calculator", "计算器"]),
        ("com.apple.systempreferences", ["System Settings", "系统设置", "System Preferences"]),
    ]
    current_l0 = layer(before_snapshot, 0)
    current_owner = current_l0[0]["owner"] if current_l0 else ""
    chosen = None
    for bid, names in candidates:
        if not owner_matches(current_owner, names):
            chosen = (bid, names)
            break
    if not chosen:
        print("  D1 自动收编跳过：无可用非聚焦候选陌生 App")
        return

    bid, expected_names = chosen
    was_running = _is_process_running(bid)
    prev_adopted_count = int(before_snapshot.get("autoAdoptedCount") or 0)
    print(f"  D1 外部启动陌生 App ({bid}, pre-running={was_running})，当前焦点={current_owner}")
    try:
        subprocess.run(["open", "-b", bid], check=True, timeout=5)
        d_adopted = dump_until("D1_auto_adopt", shots_dir, expected_names, expected_eid=None, timeout=8.0)
        l0 = layer(d_adopted, 0)
        slot = d_adopted.get("stageSlotQuartz") or [0, 0, 0, 0]
        new_adopted_count = int(d_adopted.get("autoAdoptedCount") or 0)
        last_adopted = d_adopted.get("lastAdoptedEntityId") or ""
        print(
            f"  D1 自动收编结果: L0={[(g['owner'], g['x'], g['y'], g['width'], g['height']) for g in l0[:2]]} "
            f"slot={slot} autoAdoptedCount={prev_adopted_count}->{new_adopted_count} lastAdopted={last_adopted}"
        )
        assert d_adopted.get("viewMode") == "stage" and d_adopted.get("perimeterStageActive") is True, (
            "外部启动后舞台意外退出"
        )
        assert len(l0) >= 2 and owner_matches(l0[0]["owner"], expected_names), (
            f"外部启动的 {expected_names} 未被自动收编至 L0[0]: L0={l0[:3]}"
        )
        assert l0[1]["owner"] == "MacStage", (
            f"被替换的旧 App ({current_owner}) 未下沉至背景窗之后 (BUG-083): L0={l0[:3]}"
        )
        foreign = d_adopted.get("foreignWindowsAboveBackdrop") or []
        assert not foreign, f"自动收编后背景窗之上仍有外部残留窗口: {foreign}"
        ok, msg = window_fits_slot_universal(l0[0], slot)
        assert ok, f"自动收编窗口未适配进舞台槽位: {msg}"
        drawer = find_right_drawer_panel(d_adopted)
        if drawer:
            assert l0[0]["x"] + l0[0]["width"] <= drawer["x"] + 2, (
                f"自动收编窗口与右抽屉重叠: win={l0[0]} drawer={drawer}"
            )
        if "autoAdoptedCount" in d_adopted:
            assert new_adopted_count > prev_adopted_count, (
                f"autoAdoptedCount 未递增: {prev_adopted_count} -> {new_adopted_count}"
            )
    finally:
        if not was_running:
            subprocess.run(
                ["osascript", "-e", f'tell application id "{bid}" to quit'],
                capture_output=True, timeout=4,
            )
            time.sleep(0.4)


def main():
    ap = argparse.ArgumentParser(description="MacStage Round 3 通用陌生 App 端到端验证脚本")
    ap.add_argument("--shots", help="保存合成截图的目录")
    ap.add_argument("--stranger-apps", action="store_true", help="启用陌生 App 零振荡与多窗深度校验")
    ap.add_argument("--max-apps", type=int, default=6, help="1 栏轮测最多抽取的运行中窗口数（默认 6）")
    ap.add_argument("--skip-auto-adopt", action="store_true", help="跳过外部新开 App 自动收编实机测试")
    args = ap.parse_args()
    if args.shots:
        os.makedirs(args.shots, exist_ok=True)

    failures = []
    multi_col_latencies_ms = []

    def run(label, fn):
        try:
            fn()
        except AssertionError as e:
            failures.append(f"{label}: {e}")
            print(f"  ✗ {label}: {e}")

    try:
        print("A. 统一舞台 1 栏动态全 App 切换 & 右侧聚合 44pt 顶栏 + 4pt 抽屉缝" + ("（陌生 App 零振荡模式）" if args.stranger_apps else ""))
        trigger("switch-focus")
        time.sleep(0.5)
        d0 = dump("A0_probe", None, lite=True)
        t_probe = time.time()
        while (d0.get("viewMode") != "stage" or d0.get("ribbonMaxColumns") != 1) and time.time() - t_probe < 3.0:
            time.sleep(0.20)
            d0 = dump("A0_probe", None, lite=True)

        entity_names = build_entity_names(d0)
        ordered_all_init = list(d0.get("ribbonOrderedIds") or [])
        if not ordered_all_init:
            ordered_all_init = [c["id"] for c in d0.get("spatialCards", []) if c.get("windowCount", 0) > 0]
        if not ordered_all_init:
            raise SystemExit("当前没有检测到任何已开窗的应用，请先打开至少 1 个桌面应用后再运行验证。")

        active0 = d0.get("activeEntityId") or ordered_all_init[0]
        expect0 = entity_names.get(active0, "?")
        d = dump_until("A0_focus", args.shots, expect0, expected_eid=active0)
        run("A0", lambda: check_focus("A0", d, expect0))

        # 动态轮测本机当前真实运行的所有窗口实体（零个人 App 硬编码！）
        targets = [eid for eid in ordered_all_init if eid != active0][:max(1, args.max_apps - 1)]
        last_focus_d = d
        for i, eid in enumerate(targets, 1):
            exp_name = entity_names.get(eid, "?")
            trigger("select-entity", eid)
            time.sleep(0.30)
            di = dump_until(f"A{i}_{eid}", args.shots, exp_name, expected_eid=eid)
            last_focus_d = di
            run(f"A{i}", lambda di=di, eid=eid, exp_name=exp_name: check_focus(f"A{i} {eid}", di, exp_name))
            if args.stranger_apps:
                run(f"A{i}_zero_osc", lambda eid=eid, exp_name=exp_name: check_zero_oscillation(f"A{i}_{eid}", eid, exp_name))

        # D1: 外部启动/激活陌生 App 自动收编测试（BUG-081 / BUG-083）
        if not args.skip_auto_adopt:
            print("D. 外部启动陌生 App 自动收编 & 旧窗下沉零重叠验证（BUG-081 / BUG-083）")
            run("D1_auto_adopt", lambda: verify_external_launch_auto_adoption(args.shots, last_focus_d))

        print("B. 连排 2/3 栏（外缘 0pt 贴边 + 6pt 栏缝）、全量滚动、自定义固定前排与切窗测速")
        trigger("set-ribbon-cols", "2")
        time.sleep(0.20)
        trigger("switch-ribbon")
        time.sleep(0.30)
        trigger("ribbon-scroll", "front")
        time.sleep(0.30)
        min_2col = 2 if len(ordered_all_init) >= 2 else 1
        d2 = dump_ribbon("B1_ribbon2", args.shots, min_cols=min_2col, expect_max_cols=2)
        run("B1", lambda: check_ribbon("B1 2栏", d2, 1, multi_col_latencies_ms))
        ordered_all = list(d2.get("ribbonOrderedIds") or ordered_all_init)
        orig_pinned = list(d2.get("ribbonPinnedIds") or [])
        frozen_b1 = list(d2.get("ribbonFrozenIds") or [])
        scrollable_b1 = list(d2.get("ribbonScrollableIds") or [])

        # B1b: 2 栏全量逐步滚动（覆盖本机每一个后台 App，实测每次多栏切换耗时 ms）
        if len(scrollable_b1) > max(1, (d2.get("ribbonEffectiveColumns") or 2) - len(frozen_b1)):
            def check_scroll_all_2col():
                cur_d = d2
                for step_i in range(1, 12):
                    cur_vis = list(cur_d.get("ribbonIds") or [])
                    cur_scr = list(cur_d.get("ribbonScrollableIds") or [])
                    if not cur_scr or (cur_vis and cur_vis[-1] == cur_scr[-1]):
                        break
                    t_sw0 = time.perf_counter()
                    trigger("ribbon-scroll", "1")
                    time.sleep(0.35)
                    cur_d = dump_ribbon(f"B1b_scroll_{step_i}", args.shots, min_cols=1, expect_max_cols=2)
                    wall_ms = round((time.perf_counter() - t_sw0) * 1000.0, 1)
                    print(f"      2栏步进#{step_i} 实测墙钟={wall_ms}ms engine={cur_d.get('lastSwitchLatencyMs', '?')}ms")
                    check_ribbon(f"B1b 2栏滚动#{step_i}", cur_d, 1, multi_col_latencies_ms)
            run("B1b", check_scroll_all_2col)
            trigger("ribbon-scroll", "front")
            time.sleep(0.30)

        # B1c: 固定常驻左侧 + 滚动
        slot_w_b1 = (d2.get("stageSlotQuartz") or [0, 0, 1400, 800])[2]
        half_cap = max(480, (slot_w_b1 - EXPECTED_COLUMN_GAP_PT) // 2)
        known_mw = dict(d2.get("knownMinWidths") or {})
        unpinned_cands = [eid for eid in ordered_all if eid not in orig_pinned]
        fit_unpinned = [eid for eid in unpinned_cands if (known_mw.get(eid) or 0) <= half_cap]
        if fit_unpinned and len(ordered_all) >= 2:
            pin_target = fit_unpinned[-1]
            trigger("ribbon-pin", f"first:{pin_target}")
            time.sleep(0.35)
            trigger("ribbon-scroll", "1")
            time.sleep(0.40)
            d_pin = dump_ribbon("B1c_pin", args.shots, min_cols=1, expect_max_cols=2)
            def check_pin():
                got_vis = list(d_pin.get("ribbonIds") or [])
                got_frz = list(d_pin.get("ribbonFrozenIds") or [])
                print(f"  B1c 固定常驻+滚动: target={pin_target} off={d_pin.get('ribbonOffset')} frozen={got_frz} vis={got_vis}")
                assert got_frz and got_frz[0] == pin_target, f"期望 {pin_target} 常驻冻结，实际 {got_frz}"
                assert got_vis and got_vis[0] == pin_target, f"滚动后固定项被滚走了: {got_vis}"
                if len(ordered_all) >= 3 and (d_pin.get("ribbonEffectiveColumns") or 1) >= 2:
                    assert d_pin.get("ribbonOffset") == 1, f"右侧未滚动: off={d_pin.get('ribbonOffset')}"
            run("B1c", check_pin)
            trigger("ribbon-scroll", "front")
            time.sleep(0.25)
            trigger("ribbon-pin", pin_target)
            time.sleep(0.25)

        # B1d: 底部轨道自由拖拽重排（含跨固定边界 pin/unpin，测完还原）
        orig_base_order = list(d2.get("ribbonBaseOrderIds") or [])
        if len(ordered_all) >= 3:
            def check_free_reorder():
                try:
                    trigger("ribbon-pin", "clear")
                    time.sleep(0.25)
                    d_clean = dump_ribbon("B1d_clean", None, min_cols=1, expect_max_cols=2)
                    cur_ord = list(d_clean.get("ribbonOrderedIds") or [])
                    assert len(cur_ord) >= 3, f"可排序实体不足: {cur_ord}"
                    fit_ord = [eid for eid in cur_ord if (known_mw.get(eid) or 0) <= half_cap]
                    drag_id = fit_ord[-1] if fit_ord else cur_ord[-1]
                    trigger("ribbon-reorder", f"{drag_id}:0")
                    time.sleep(0.35)
                    d_moved = dump_ribbon("B1d_reorder", args.shots, min_cols=1, expect_max_cols=2)
                    got_ord = list(d_moved.get("ribbonOrderedIds") or [])
                    got_base = list(d_moved.get("ribbonBaseOrderIds") or [])
                    assert got_ord and got_ord[0] == drag_id, f"自由拖到首位失败: got={got_ord}"
                    assert got_base and got_base[0] == drag_id, f"基础顺序未同步持久化: got={got_base}"
                    assert not (d_moved.get("ribbonPinnedIds") or []), "无固定区拖排不应自动锁定"
                    check_ribbon("B1d_无固定拖排", d_moved, 1, multi_col_latencies_ms)

                    pin_candidates = [eid for eid in got_ord[1:] if (known_mw.get(eid) or 0) <= half_cap]
                    pin_anchor = pin_candidates[0] if pin_candidates else got_ord[1]
                    trigger("ribbon-pin", f"first:{pin_anchor}")
                    time.sleep(0.30)
                    cross_candidates = [eid for eid in got_ord if eid != pin_anchor and (known_mw.get(eid) or 0) <= half_cap]
                    cross_id = cross_candidates[-1] if cross_candidates else got_ord[-1]
                    trigger("ribbon-reorder", f"{cross_id}:0")
                    time.sleep(0.35)
                    d_cross_in = dump_ribbon("B1d_cross_in", None, min_cols=1, expect_max_cols=2)
                    pinned_in = list(d_cross_in.get("ribbonPinnedIds") or [])
                    assert len(pinned_in) >= 2 and pinned_in[0] == cross_id and pin_anchor in pinned_in, (
                        f"拖入固定区应自动固定且保留 {pin_anchor}: pinned={pinned_in}"
                    )
                    out_idx = min(len(got_ord) - 1, 2)
                    trigger("ribbon-reorder", f"{cross_id}:{out_idx}")
                    time.sleep(0.35)
                    d_cross_out = dump_ribbon("B1d_cross_out", None, min_cols=1, expect_max_cols=2)
                    pinned_out = list(d_cross_out.get("ribbonPinnedIds") or [])
                    assert cross_id not in pinned_out and pinned_out == [pin_anchor], (
                        f"拖出固定区应自动解除 {cross_id}: pinned={pinned_out}"
                    )
                    check_ribbon("B1d_跨边界拖出", d_cross_out, 1, multi_col_latencies_ms)
                finally:
                    trigger("ribbon-pin", "clear")
                    time.sleep(0.20)
                    for idx, eid_item in enumerate(orig_base_order):
                        trigger("ribbon-reorder", f"{eid_item}:{idx}")
                        time.sleep(0.06)
                    for pid_item in orig_pinned:
                        trigger("ribbon-pin", pid_item)
                        time.sleep(0.15)
                    trigger("ribbon-scroll", "front")
                    time.sleep(0.30)
                    dump_ribbon("B1d_restore", None, min_cols=1, expect_max_cols=2)
            run("B1d", check_free_reorder)

        # B2: 3 栏动态扫描（自动降栏、6pt 栏缝与零重叠）
        trigger("set-ribbon-cols", "3")
        time.sleep(0.35)
        trigger("ribbon-scroll", "front")
        time.sleep(0.35)
        d3 = dump_ribbon("B2_ribbon3", args.shots, min_cols=1, expect_max_cols=3)
        def check_3col_sweep():
            check_ribbon("B2 3栏#0", d3, 1, multi_col_latencies_ms)
            cur_d = d3
            for step_i in range(1, 12):
                cur_vis = list(cur_d.get("ribbonIds") or [])
                cur_scr = list(cur_d.get("ribbonScrollableIds") or [])
                if not cur_scr or (cur_vis and cur_vis[-1] == cur_scr[-1]):
                    break
                trigger("ribbon-scroll", "1")
                time.sleep(0.35)
                cur_d = dump_ribbon(f"B2_ribbon3_{step_i}", args.shots, min_cols=1, expect_max_cols=3)
                check_ribbon(f"B2 3栏#{step_i}", cur_d, 1, multi_col_latencies_ms)
        run("B2", check_3col_sweep)

        # B2b: 最小宽度学习上限 & 持久化能力遥测检查
        def check_sane_minw():
            d_last = dump("B2b_minw", None, lite=True)
            mw = d_last.get("knownMinWidths") or {}
            vmw = d_last.get("verifiedMinWidthsByBundleId") or {}
            persisted_cnt = d_last.get("persistedCapabilityCount")
            slot_lim = max(1800, (d_last.get("stageSlotQuartz") or [0, 0, 1800, 0])[2] + 64)
            print(f"  B2b minWidths={mw} verifiedByBundle={vmw} persistedCapabilities={persisted_cnt}")
            bad = {k: v for k, v in mw.items() if v > slot_lim or v < 120}
            bad_v = {k: v for k, v in vmw.items() if v > slot_lim or v < 120}
            assert not bad and not bad_v, f"存在异常最小宽度: bad={bad} bad_v={bad_v}"
            if persisted_cnt is not None:
                assert persisted_cnt >= 0, f"异常 persistedCapabilityCount={persisted_cnt}"
        run("B2b", check_sane_minw)

        # B3: 从多栏切回 1 栏聚焦（动态选择当前首个运行实体）
        back_eid = ordered_all[0]
        back_name = entity_names.get(back_eid, "?")
        trigger("set-ribbon-cols", "2")
        time.sleep(0.30)
        trigger("select-entity", back_eid)
        time.sleep(0.40)
        trigger("switch-focus")
        time.sleep(0.35)
        db = dump_until("B3_back_focus", args.shots, back_name, expected_eid=back_eid)
        run("B3", lambda: check_focus("B3", db, back_name))
    finally:
        print("C. 恢复空间模式与惰性归还 + C2 二次复切测速")
        trigger("switch-spatial")
        time.sleep(1.0)
        ds = dump("C_spatial", args.shots)
        t0 = time.time()
        while layer(ds, 3) and time.time() - t0 < 3.0:
            time.sleep(0.25)
            ds = dump("C_spatial", args.shots)

        def check_spatial():
            l0, hud = layer(ds, 0), layer(ds, 3)
            journals = int(ds.get("activeJournalCount") or 0)
            print(f"  C: L0={[(g['owner'], g['wid']) for g in l0[:2]]} HUD={len(hud)} activeJournals={journals}")
            assert ds.get("viewMode") == "spatial", f"viewMode={ds.get('viewMode')}"
            assert ds.get("perimeterStageActive") is False, "环绕舞台仍处于激活状态"
            assert journals > 0, f"惰性归还应保留窗口借用日志以加速二次复切，实际 activeJournalCount={journals}"
            if ds.get("spatialDisplayStyle") != "livePreview":
                assert ds.get("activeStreamCount") == 0, f"摘要风格下不应有画面流：{ds.get('activeStreamCount')}"
            assert not hud, f"浮动面板残留: {hud}"
            assert l0 and l0[0]["owner"] == "MacStage"
            if "topBarModeSwitchInRightGroup" in ds:
                assert ds["topBarModeSwitchInRightGroup"] is True, "空间模式顶栏 [空间|舞台] 未位于右侧组"
        run("C", check_spatial)

        # C2: 空间 -> 1 栏舞台二次复切（动态选首个已开窗实体）
        names_c2 = build_entity_names(ds)
        alive_c2 = [c["id"] for c in ds.get("spatialCards", []) if c.get("windowCount", 0) > 0]
        if alive_c2:
            re_eid = alive_c2[0]
            re_name = names_c2.get(re_eid, "?")
            trigger("select-entity", re_eid)
            time.sleep(0.15)
            t_re0 = time.time()
            trigger("switch-focus")
            d_re = dump_until("C2_reenter_1col", args.shots, re_name, expected_eid=re_eid, timeout=6.0)
            reenter_sec = round(time.time() - t_re0, 2)
            print(f"  C2 二次复切 ({re_name}) 耗时={reenter_sec}s engine={d_re.get('lastSwitchLatencyMs', '?')}ms timing={d_re.get('lastTileTiming', '')}")
            run("C2", lambda: check_focus("C2 二次复切", d_re, re_name))

        trigger("switch-spatial")
        time.sleep(0.85)
        ds_final = dump("C3_spatial_final", None, lite=True)
        t_fin = time.time()
        while layer(ds_final, 3) and time.time() - t_fin < 3.0:
            time.sleep(0.25)
            ds_final = dump("C3_spatial_final", None, lite=True)

        def check_final_spatial():
            l0_f, hud_f = layer(ds_final, 0), layer(ds_final, 3)
            assert ds_final.get("viewMode") == "spatial", f"final viewMode={ds_final.get('viewMode')}"
            assert ds_final.get("perimeterStageActive") is False
            assert not hud_f, f"最终回到空间模式后不应残留 HUD: {hud_f}"
            assert l0_f and l0_f[0]["owner"] == "MacStage"
        run("C3", check_final_spatial)

    if multi_col_latencies_ms:
        s_lat = sorted(multi_col_latencies_ms)
        p50 = s_lat[len(s_lat) // 2]
        print(f"\n多栏引擎切窗延迟统计 ({len(s_lat)} 样本): min={s_lat[0]:.1f}ms p50={p50:.1f}ms max={s_lat[-1]:.1f}ms")

    if failures:
        print(f"\n失败 {len(failures)} 项")
        sys.exit(1)
    print("\n全部通过")


if __name__ == "__main__":
    main()
