#!/usr/bin/env python3
"""MacStage 通用端到端层级与陌生 App 实机验证（BUG-072）。

通过 /tmp/macstage-* 触发文件驱动开发构建（MACSTAGE_DEBUG_HARNESS）切换模式与应用，
读取 /tmp/macstage-verify-state.json 里的 onScreenGeometry（来自 CGWindowListCopyWindowInfo）做断言。
不调用 screencapture（会触发 TCC 弹窗，见 docs/decisions/0002）。

用法：
  python3 scripts/verify_stage.py [--shots DIR] [--stranger-apps] [--max-apps N]
前提：MacStage 已用 ./scripts/build.sh（非 --release）启动；本机有至少 1 个（推荐 >= 2 个）已开窗应用。
"""
import argparse
import json
import os
import shutil
import sys
import time

STATE = "/tmp/macstage-verify-state.json"
SHOT = "/tmp/macstage-ui-verify.jpg"
VALID_TOP_BAR_HEIGHTS = {44}


def trigger(name, content="", wait_consumed=True, timeout=3.0):
    path = f"/tmp/macstage-{name}"
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        f.write(content)
    os.replace(tmp, path)  # 原子写，避免应用读到空文件
    if wait_consumed and name != "dump-request":
        t0 = time.time()
        while os.path.exists(path) and time.time() - t0 < timeout:
            time.sleep(0.05)


def dump(label, shots_dir, lite=False):
    if os.path.exists(STATE):
        os.remove(STATE)
    trigger("dump-request", "lite" if lite else "")
    for _ in range(80):  # 空间模式首次自检截图冷启动可能 > 5s
        time.sleep(0.125)
        if os.path.exists(STATE) and os.path.getsize(STATE) > 10:
            break
    else:
        raise SystemExit("未收到状态快照：确认 MacStage 正在运行且为开发构建")
    time.sleep(0.12)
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
    if actual_owner == expected_name:
        return True
    al, el = (actual_owner or "").lower(), expected_name.lower()
    return al == el or (len(el) >= 3 and (el in al or al in el))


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


def dump_until(label, shots_dir, expected_name, expected_eid=None, timeout=6.0, wait_geometry=True):
    """轮询直到目标窗口位于 L0[0]、背景窗紧随其后、过渡遮罩淡出，且满足通用槽位几何收敛。"""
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
        if eid_ok and order_ok and geo_ok and not has_transition_veil(d) and not d.get("foreignWindowsAboveBackdrop"):
            break
        if time.time() - t0 > timeout:
            break
        time.sleep(0.35)
    d["_settleSeconds"] = round(time.time() - t0, 1)
    return d


def check_focus(label, d, expected_name, check_geometry=True):
    l0 = layer(d, 0)
    tops = [g for g in layer(d, 3) if g.get("width", 0) > 600]
    w0 = l0[0] if l0 else {}
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    l0_desc = [(g["owner"], g["wid"], "%d,%d %dx%d" % (g["x"], g["y"], g["width"], g["height"])) for g in l0[:2]]
    print(f"  {label}: L0={l0_desc} slot={slot} (就位 {d.get('_settleSeconds', '?')}s)")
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
    if check_geometry and slot[2] > 200:
        ok, msg = window_fits_slot_universal(w0, slot)
        assert ok, msg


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
        if any(a["x"] + a["width"] > b["x"] + 2 for a, b in zip(cols, cols[1:])):
            return False
    if bd >= 1 and slot_w > 0:
        if cols[0]["x"] < slot[0] - 12 or cols[-1]["x"] + cols[-1]["width"] > slot[0] + slot_w + 12:
            return False
        col_cap_w = slot_w / float(bd)
        if any(c["width"] > col_cap_w + 24 for c in cols):
            return False
        if slot_h > 0 and any(c["height"] > slot_h + 12 for c in cols):
            return False
    if d.get("foreignWindowsAboveBackdrop"):
        return False
    if has_transition_veil(d):
        return False
    return True


def dump_ribbon(label, shots_dir, min_cols=1, expect_max_cols=None, timeout=12.0):
    """连排可能先按等分排一次、学习能力或异步收敛后再就位，轮询到目标栏数且严格零重叠或超时。"""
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
        time.sleep(0.35)
    return dump(label, shots_dir)


def check_ribbon(label, d, min_above):
    l0 = layer(d, 0)
    bd = next((i for i, g in enumerate(l0) if g["owner"] == "MacStage"), -1)
    cols = sorted(l0[:max(0, bd)], key=lambda g: g["x"])
    cols_desc = [(g["owner"], g["x"], g["width"], g["x"] + g["width"]) for g in cols]
    print(f"  {label}: eff={d.get('ribbonEffectiveColumns')}/{d.get('ribbonMaxColumns')} off={d.get('ribbonOffset')} cols={cols_desc}")
    assert d.get("viewMode") == "stage", f"viewMode={d.get('viewMode')}"
    eff = d.get("ribbonEffectiveColumns")
    assert bd >= min_above, f"背景窗之上应有 >= {min_above} 个窗口，实际 {bd}"
    if eff is not None:
        assert bd == eff, f"背景窗之上窗口数 {bd} != ribbonEffectiveColumns {eff} (L0={[g['owner'] for g in l0[:5]]})"
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    slot_w, slot_h = slot[2], slot[3]
    if bd >= 2:
        for a, b in zip(cols, cols[1:]):
            assert a["x"] + a["width"] <= b["x"] + 2, f"严格零重叠失败: {a} (maxX={a['x']+a['width']}) 与 {b} (x={b['x']})"
        if slot_w > 0:
            col_cap_w = slot_w / float(bd)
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


def main():
    ap = argparse.ArgumentParser(description="MacStage 通用陌生 App 端到端验证脚本")
    ap.add_argument("--shots", help="保存合成截图的目录")
    ap.add_argument("--stranger-apps", action="store_true", help="启用陌生 App 零振荡与多窗深度校验")
    ap.add_argument("--max-apps", type=int, default=6, help="1 栏轮测最多抽取的运行中窗口数（默认 6）")
    args = ap.parse_args()
    if args.shots:
        os.makedirs(args.shots, exist_ok=True)

    failures = []

    def run(label, fn):
        try:
            fn()
        except AssertionError as e:
            failures.append(f"{label}: {e}")
            print(f"  ✗ {label}: {e}")

    try:
        print("A. 统一舞台 1 栏动态全 App 切换" + ("（陌生 App 零振荡模式）" if args.stranger_apps else ""))
        trigger("switch-focus")
        time.sleep(0.6)
        d0 = dump("A0_probe", None, lite=True)
        t_probe = time.time()
        while (d0.get("viewMode") != "stage" or d0.get("ribbonMaxColumns") != 1) and time.time() - t_probe < 3.0:
            time.sleep(0.25)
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
        for i, eid in enumerate(targets, 1):
            exp_name = entity_names.get(eid, "?")
            trigger("select-entity", eid)
            time.sleep(0.4)
            di = dump_until(f"A{i}_{eid}", args.shots, exp_name, expected_eid=eid)
            run(f"A{i}", lambda di=di, eid=eid, exp_name=exp_name: check_focus(f"A{i} {eid}", di, exp_name))
            if args.stranger_apps:
                run(f"A{i}_zero_osc", lambda eid=eid, exp_name=exp_name: check_zero_oscillation(f"A{i}_{eid}", eid, exp_name))

        print("B. 连排 2/3 栏、全量滚动、自定义固定前排与底部滚动条")
        trigger("set-ribbon-cols", "2")
        time.sleep(0.25)
        trigger("switch-ribbon")
        time.sleep(0.4)
        trigger("ribbon-scroll", "front")
        time.sleep(0.4)
        min_2col = 2 if len(ordered_all_init) >= 2 else 1
        d2 = dump_ribbon("B1_ribbon2", args.shots, min_cols=min_2col, expect_max_cols=2)
        run("B1", lambda: check_ribbon("B1 2栏", d2, 1))
        ordered_all = list(d2.get("ribbonOrderedIds") or ordered_all_init)
        orig_pinned = list(d2.get("ribbonPinnedIds") or [])
        frozen_b1 = list(d2.get("ribbonFrozenIds") or [])
        scrollable_b1 = list(d2.get("ribbonScrollableIds") or [])

        # B1b: 2 栏全量逐步滚动（覆盖本机每一个后台 App）
        if len(scrollable_b1) > max(1, (d2.get("ribbonEffectiveColumns") or 2) - len(frozen_b1)):
            def check_scroll_all_2col():
                cur_d = d2
                for step_i in range(1, 12):
                    cur_vis = list(cur_d.get("ribbonIds") or [])
                    cur_scr = list(cur_d.get("ribbonScrollableIds") or [])
                    if not cur_scr or (cur_vis and cur_vis[-1] == cur_scr[-1]):
                        break
                    trigger("ribbon-scroll", "1")
                    time.sleep(0.45)
                    cur_d = dump_ribbon(f"B1b_scroll_{step_i}", args.shots, min_cols=1, expect_max_cols=2)
                    check_ribbon(f"B1b 2栏滚动#{step_i}", cur_d, 1)
            run("B1b", check_scroll_all_2col)
            trigger("ribbon-scroll", "front")
            time.sleep(0.35)

        # B1c: 固定常驻左侧 + 滚动
        slot_w_b1 = (d2.get("stageSlotQuartz") or [0, 0, 1400, 800])[2]
        half_cap = max(480, slot_w_b1 // 2)
        known_mw = dict(d2.get("knownMinWidths") or {})
        unpinned_cands = [eid for eid in ordered_all if eid not in orig_pinned]
        fit_unpinned = [eid for eid in unpinned_cands if (known_mw.get(eid) or 0) <= half_cap]
        if fit_unpinned and len(ordered_all) >= 2:
            pin_target = fit_unpinned[-1]
            trigger("ribbon-pin", f"first:{pin_target}")
            time.sleep(0.45)
            trigger("ribbon-scroll", "1")
            time.sleep(0.5)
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
            time.sleep(0.3)

        # B1d: 底部轨道自由拖拽重排（含跨固定边界 pin/unpin，测完还原）
        orig_base_order = list(d2.get("ribbonBaseOrderIds") or [])
        if len(ordered_all) >= 3:
            def check_free_reorder():
                try:
                    trigger("ribbon-pin", "clear")
                    time.sleep(0.3)
                    d_clean = dump_ribbon("B1d_clean", None, min_cols=1, expect_max_cols=2)
                    cur_ord = list(d_clean.get("ribbonOrderedIds") or [])
                    assert len(cur_ord) >= 3, f"可排序实体不足: {cur_ord}"
                    fit_ord = [eid for eid in cur_ord if (known_mw.get(eid) or 0) <= half_cap]
                    drag_id = fit_ord[-1] if fit_ord else cur_ord[-1]
                    trigger("ribbon-reorder", f"{drag_id}:0")
                    time.sleep(0.45)
                    d_moved = dump_ribbon("B1d_reorder", args.shots, min_cols=1, expect_max_cols=2)
                    got_ord = list(d_moved.get("ribbonOrderedIds") or [])
                    got_base = list(d_moved.get("ribbonBaseOrderIds") or [])
                    assert got_ord and got_ord[0] == drag_id, f"自由拖到首位失败: got={got_ord}"
                    assert got_base and got_base[0] == drag_id, f"基础顺序未同步持久化: got={got_base}"
                    assert not (d_moved.get("ribbonPinnedIds") or []), "无固定区拖排不应自动锁定"
                    check_ribbon("B1d_无固定拖排", d_moved, 1)

                    pin_candidates = [eid for eid in got_ord[1:] if (known_mw.get(eid) or 0) <= half_cap]
                    pin_anchor = pin_candidates[0] if pin_candidates else got_ord[1]
                    trigger("ribbon-pin", f"first:{pin_anchor}")
                    time.sleep(0.35)
                    cross_candidates = [eid for eid in got_ord if eid != pin_anchor and (known_mw.get(eid) or 0) <= half_cap]
                    cross_id = cross_candidates[-1] if cross_candidates else got_ord[-1]
                    trigger("ribbon-reorder", f"{cross_id}:0")
                    time.sleep(0.45)
                    d_cross_in = dump_ribbon("B1d_cross_in", None, min_cols=1, expect_max_cols=2)
                    pinned_in = list(d_cross_in.get("ribbonPinnedIds") or [])
                    assert len(pinned_in) >= 2 and pinned_in[0] == cross_id and pin_anchor in pinned_in, (
                        f"拖入固定区应自动固定且保留 {pin_anchor}: pinned={pinned_in}"
                    )
                    out_idx = min(len(got_ord) - 1, 2)
                    trigger("ribbon-reorder", f"{cross_id}:{out_idx}")
                    time.sleep(0.45)
                    d_cross_out = dump_ribbon("B1d_cross_out", None, min_cols=1, expect_max_cols=2)
                    pinned_out = list(d_cross_out.get("ribbonPinnedIds") or [])
                    assert cross_id not in pinned_out and pinned_out == [pin_anchor], (
                        f"拖出固定区应自动解除 {cross_id}: pinned={pinned_out}"
                    )
                    check_ribbon("B1d_跨边界拖出", d_cross_out, 1)
                finally:
                    trigger("ribbon-pin", "clear")
                    time.sleep(0.25)
                    for idx, eid_item in enumerate(orig_base_order):
                        trigger("ribbon-reorder", f"{eid_item}:{idx}")
                        time.sleep(0.08)
                    for pid_item in orig_pinned:
                        trigger("ribbon-pin", pid_item)
                        time.sleep(0.18)
                    trigger("ribbon-scroll", "front")
                    time.sleep(0.35)
                    dump_ribbon("B1d_restore", None, min_cols=1, expect_max_cols=2)
            run("B1d", check_free_reorder)

        # B2: 3 栏动态扫描（自动降栏与零重叠）
        trigger("set-ribbon-cols", "3")
        time.sleep(0.45)
        trigger("ribbon-scroll", "front")
        time.sleep(0.45)
        d3 = dump_ribbon("B2_ribbon3", args.shots, min_cols=1, expect_max_cols=3)
        def check_3col_sweep():
            check_ribbon("B2 3栏#0", d3, 1)
            cur_d = d3
            for step_i in range(1, 12):
                cur_vis = list(cur_d.get("ribbonIds") or [])
                cur_scr = list(cur_d.get("ribbonScrollableIds") or [])
                if not cur_scr or (cur_vis and cur_vis[-1] == cur_scr[-1]):
                    break
                trigger("ribbon-scroll", "1")
                time.sleep(0.45)
                cur_d = dump_ribbon(f"B2_ribbon3_{step_i}", args.shots, min_cols=1, expect_max_cols=3)
                check_ribbon(f"B2 3栏#{step_i}", cur_d, 1)
        run("B2", check_3col_sweep)

        # B2b: 最小宽度学习上限检查（允许宽专业软件 <= max(1800, slotW)，仅拦截非法负值/极小/天文数值）
        def check_sane_minw():
            d_last = dump("B2b_minw", None, lite=True)
            mw = d_last.get("knownMinWidths") or {}
            vmw = d_last.get("verifiedMinWidthsByBundleId") or {}
            slot_lim = max(1800, (d_last.get("stageSlotQuartz") or [0, 0, 1800, 0])[2] + 64)
            print(f"  B2b minWidths={mw} verifiedByBundle={vmw}")
            bad = {k: v for k, v in mw.items() if v > slot_lim or v < 120}
            bad_v = {k: v for k, v in vmw.items() if v > slot_lim or v < 120}
            assert not bad and not bad_v, f"存在异常最小宽度: bad={bad} bad_v={bad_v}"
        run("B2b", check_sane_minw)

        # B3: 从多栏切回 1 栏聚焦（动态选择当前首个运行实体）
        back_eid = ordered_all[0]
        back_name = entity_names.get(back_eid, "?")
        trigger("set-ribbon-cols", "2")
        time.sleep(0.35)
        trigger("select-entity", back_eid)
        time.sleep(0.5)
        trigger("switch-focus")
        time.sleep(0.4)
        db = dump_until("B3_back_focus", args.shots, back_name, expected_eid=back_eid)
        run("B3", lambda: check_focus("B3", db, back_name))
    finally:
        print("C. 恢复空间模式与惰性归还 + C2 二次复切测速")
        trigger("switch-spatial")
        time.sleep(1.1)
        ds = dump("C_spatial", args.shots)
        t0 = time.time()
        while layer(ds, 3) and time.time() - t0 < 3.0:
            time.sleep(0.3)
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
            print(f"  C2 二次复切 ({re_name}) 耗时={reenter_sec}s timing={d_re.get('lastTileTiming', '')}")
            run("C2", lambda: check_focus("C2 二次复切", d_re, re_name))

        trigger("switch-spatial")
        time.sleep(0.9)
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

    if failures:
        print(f"\n失败 {len(failures)} 项")
        sys.exit(1)
    print("\n全部通过")


if __name__ == "__main__":
    main()
