#!/usr/bin/env python3
"""MacStage 端到端层级验证。

通过 /tmp/macstage-* 触发文件驱动开发构建（MACSTAGE_DEBUG_HARNESS）切换模式与应用，
读取 /tmp/macstage-verify-state.json 里的 onScreenGeometry（来自 CGWindowListCopyWindowInfo）做断言。
不调用 screencapture（会触发 TCC 弹窗，见 docs/decisions/0002）。

用法：python3 scripts/verify_stage.py [--shots DIR]
前提：MacStage 已用 ./scripts/build.sh（非 --release）启动；微信/Claude/Antigravity/系统设置/终端已开窗。
"""
import argparse
import json
import os
import shutil
import sys
import time

STATE = "/tmp/macstage-verify-state.json"
SHOT = "/tmp/macstage-ui-verify.jpg"

OWNER = {
    "agent-antigravity": "Antigravity",
    "app-wechat": "微信",
    "agent-claude": "Claude",
    "app-com-apple-systempreferences": "系统设置",
    "app-com-apple-terminal": "终端",
}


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


def dump(label, shots_dir):
    if os.path.exists(STATE):
        os.remove(STATE)
    trigger("dump-request")
    for _ in range(80):  # 空间模式首次自检截图冷启动可能 > 5s
        time.sleep(0.125)
        if os.path.exists(STATE) and os.path.getsize(STATE) > 10:
            break
    else:
        raise SystemExit("未收到状态快照：确认 MacStage 正在运行且为开发构建")
    time.sleep(0.15)
    with open(STATE) as f:
        data = json.load(f)
    if shots_dir and os.path.exists(SHOT):
        shutil.copy(SHOT, os.path.join(shots_dir, f"{label}.jpg"))
    return data


def layer(d, n):
    return [g for g in d.get("onScreenGeometry", []) if g.get("layer") == n]


def has_transition_veil(d):
    return any(
        g.get("owner") == "MacStage" and g.get("width", 0) > 600 and g.get("height", 0) > 200
        for g in layer(d, 3)
    )


def dump_until(label, shots_dir, owner, timeout=6.0, wait_geometry=True):
    """轮询直到 owner 位于 L0[0]、背景窗紧随其后、过渡遮罩淡出，且（可缩放窗口）已收敛到聚焦槽位尺寸。"""
    t0 = time.time()
    while True:
        d = dump(label, shots_dir)
        l0 = layer(d, 0)
        order_ok = len(l0) >= 2 and l0[0]["owner"] == owner and l0[1]["owner"] == "MacStage"
        geo_ok = True
        if order_ok and wait_geometry and owner not in ("系统设置",):
            slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
            if slot[2] > 400:
                w0 = l0[0]
                geo_ok = (abs(w0["width"] - slot[2]) <= 36 and abs(w0["height"] - slot[3]) <= 36
                          and abs(w0["x"] - slot[0]) <= 28 and abs(w0["y"] - slot[1]) <= 28)
        if order_ok and geo_ok and not has_transition_veil(d) and not d.get("foreignWindowsAboveBackdrop"):
            break
        if time.time() - t0 > timeout:
            break
        time.sleep(0.35)
    d["_settleSeconds"] = round(time.time() - t0, 1)
    return d


def check_focus(label, d, owner, check_geometry=True):
    l0 = layer(d, 0)
    tops = [g for g in layer(d, 3) if g.get("width", 0) > 1000]
    w0 = l0[0] if l0 else {}
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    l0_desc = [(g['owner'], g['wid'], "%d,%d %dx%d" % (g['x'], g['y'], g['width'], g['height'])) for g in l0[:2]]
    print(f"  {label}: L0={l0_desc} slot={slot} (就位 {d.get('_settleSeconds', '?')}s)")
    print(f"      平铺耗时: {d.get('lastTileTiming', '')}")
    assert d.get("viewMode") == "stage", f"viewMode={d.get('viewMode')}"
    assert d.get("ribbonMaxColumns") == 1, f"期望 1 栏舞台，实际 maxCols={d.get('ribbonMaxColumns')}"
    assert d.get("ribbonEffectiveColumns") == 1, f"期望 effCols=1，实际 eff={d.get('ribbonEffectiveColumns')}"
    assert d.get("perimeterStageActive") is True, "环绕舞台未激活"
    assert d.get("activeStreamCount") == 0, f"采集流未关闭: {d.get('activeStreamCount')}"
    assert any(g.get("height") == 102 for g in tops), f"顶栏高度异常: {tops}"
    bars = [g for g in layer(d, 3) if g.get("width", 0) > 1000 and g.get("height") == 40]
    assert bars, f"1 栏舞台统一 40pt 底栏未显示: L3={layer(d, 3)}"
    assert not has_transition_veil(d), f"过渡毛玻璃遮罩未正常淡出: L3={layer(d, 3)}"
    assert len(l0) >= 2 and l0[0]["owner"] == owner, f"L0[0] 应为 {owner}，实际 {l0[:2]}"
    assert l0[1]["owner"] == "MacStage", f"L0[1] 应为背景窗，实际 {l0[1]}"
    foreign = d.get("foreignWindowsAboveBackdrop") or []
    assert not foreign, f"背景窗之上露出外部窗口: {foreign}"
    if check_geometry and slot[2] > 400 and owner not in ("系统设置",):
        # 终端按字符行列取整（最多差 ~24px）；其余可缩放 App 应精确贴合槽位（允许 28px 容差）
        sx, sy, sw, sh = slot
        dw = abs(w0["width"] - sw)
        dh = abs(w0["height"] - sh)
        dx = abs(w0["x"] - sx)
        dy = abs(w0["y"] - sy)
        # 居中后的终端允许左右/上下各半个字符格
        assert dw <= 36 and dh <= 36 and dx <= 28 and dy <= 28, (
            f"聚焦窗口几何未贴合槽位: win=({w0['x']},{w0['y']} {w0['width']}x{w0['height']}) vs slot=({sx},{sy} {sw}x{sh})"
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
    slot_w = slot[2]
    if bd >= 2:
        if any(a["x"] + a["width"] > b["x"] + 2 for a, b in zip(cols, cols[1:])):
            return False
    if bd >= 1 and slot_w > 0:
        if cols[0]["x"] < slot[0] - 8 or cols[-1]["x"] + cols[-1]["width"] > slot[0] + slot_w + 8:
            return False
    if bd >= 2:
        has_term = any(c["owner"] == "终端" for c in cols)
        w_tol = 16 if has_term else 4
        h_tol = 24 if has_term else 4
        resizable = [c for c in cols if c["owner"] not in ("系统设置",)]
        if len(resizable) >= 2 and max(abs(a["width"] - b["width"]) for a, b in zip(resizable, resizable[1:])) > w_tol:
            return False
        if slot_w > 0 and any(c["width"] > (slot_w // bd) + w_tol for c in cols if c["owner"] in ("系统设置",)):
            return False
        if max(abs(a["height"] - b["height"]) for a, b in zip(cols, cols[1:])) > h_tol:
            return False
    if d.get("foreignWindowsAboveBackdrop"):
        return False
    if has_transition_veil(d):
        return False
    return True


def dump_ribbon(label, shots_dir, min_cols=1, expect_max_cols=None, timeout=12.0):
    """连排可能先按等分排一次、发现最小宽度或异步收敛后再就位，轮询到目标栏数且严格零重叠或超时。"""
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
    cols_desc = [(g["owner"], g["x"], g["width"], g["x"] + g["width"]) for g in sorted(l0[:max(0, next((i for i, g in enumerate(l0) if g["owner"] == "MacStage"), 0))], key=lambda g: g["x"])]
    print(f"  {label}: eff={d.get('ribbonEffectiveColumns')}/{d.get('ribbonMaxColumns')} off={d.get('ribbonOffset')} cols={cols_desc}")
    assert d.get("viewMode") == "stage", f"viewMode={d.get('viewMode')}"
    bd = next((i for i, g in enumerate(l0) if g["owner"] == "MacStage"), -1)
    eff = d.get("ribbonEffectiveColumns")
    assert bd >= min_above, f"背景窗之上应有 >= {min_above} 个窗口，实际 {bd}"
    if eff is not None:
        assert bd == eff, f"背景窗之上窗口数 {bd} != ribbonEffectiveColumns {eff} (L0={[g['owner'] for g in l0[:5]]})"
    slot = d.get("stageSlotQuartz") or [0, 0, 0, 0]
    slot_w = slot[2]
    cols = sorted(l0[:bd], key=lambda g: g["x"])
    if bd >= 2:
        for a, b in zip(cols, cols[1:]):
            assert a["x"] + a["width"] <= b["x"] + 2, f"严格零重叠失败: {a} (maxX={a['x']+a['width']}) 与 {b} (x={b['x']})"
        has_term = any(c["owner"] == "终端" for c in cols)
        w_tol = 16 if has_term else 4
        h_tol = 24 if has_term else 10
        resizable = [c for c in cols if c["owner"] not in ("系统设置",)]
        for a, b in zip(resizable, resizable[1:]):
            assert abs(a["width"] - b["width"]) <= w_tol, f"连排各栏宽度不一致: {a['owner']}({a['width']}) vs {b['owner']}({b['width']})"
        if slot_w > 0:
            for c in cols:
                if c["owner"] in ("系统设置",):
                    assert c["width"] <= (slot_w // bd) + w_tol, f"固定宽窗口超出槽位等宽上限: {c['owner']}({c['width']}) > {slot_w // bd}"
        for a, b in zip(cols, cols[1:]):
            assert abs(a["height"] - b["height"]) <= h_tol, f"连排各栏高度不一致: {a['owner']}({a['height']}) vs {b['owner']}({b['height']})"
    foreign = d.get("foreignWindowsAboveBackdrop") or []
    assert not foreign, f"背景窗之上露出外部窗口: {foreign}"
    if bd >= 1 and slot_w > 0:
        assert cols[0]["x"] >= slot[0] - 8 and cols[-1]["x"] + cols[-1]["width"] <= slot[0] + slot_w + 8, (
            f"连排窗口越界: cols={cols} slot={slot}"
        )
    bars = [g for g in layer(d, 3) if g.get("width", 0) > 1000 and g.get("height") == 40]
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--shots", help="保存合成截图的目录")
    args = ap.parse_args()
    if args.shots:
        os.makedirs(args.shots, exist_ok=True)

    failures = []
    skipped = []

    def run(label, fn):
        try:
            fn()
        except AssertionError as e:
            failures.append(f"{label}: {e}")
            print(f"  ✗ {label}: {e}")

    try:
        print("A. 统一舞台 1 栏连续切换")
        trigger("switch-focus")
        time.sleep(0.6)
        d0 = dump("A0_probe", None)
        t_probe = time.time()
        while (d0.get("viewMode") != "stage" or d0.get("ribbonMaxColumns") != 1) and time.time() - t_probe < 3.0:
            time.sleep(0.25)
            d0 = dump("A0_probe", None)
        expect0 = OWNER.get(d0.get("activeEntityId"), "?")
        d = dump_until("A0_focus", args.shots, expect0)
        def check_a0():
            try:
                check_focus("A0", d, expect0)
            except AssertionError as e:
                raise AssertionError(
                    f"{e} (d0.active={d0.get('activeEntityId')} d.active={d.get('activeEntityId')} docked={d.get('curtainDockedEntityId')})"
                )
        run("A0", check_a0)
        # 只测当前确实开着窗口的应用；未运行的标记为跳过，而不是失败
        alive = {c["id"] for c in d.get("spatialCards", []) if c.get("windowCount", 0) > 0}
        for i, eid in enumerate(["app-wechat", "agent-claude", "app-com-apple-systempreferences",
                                 "app-com-apple-terminal", "agent-antigravity"], 1):
            if eid not in alive:
                skipped.append(eid)
                print(f"  - A{i} {eid}: 未运行或无窗口，跳过")
                continue
            trigger("select-entity", eid)
            time.sleep(0.4)
            di = dump_until(f"A{i}_{eid}", args.shots, OWNER[eid])
            run(f"A{i}", lambda di=di, eid=eid: check_focus(f"A{i} {eid}", di, OWNER[eid]))

        print("B. 连排 2/3 栏、全量滚动、自定义固定前排与底部滚动条")
        trigger("set-ribbon-cols", "2")
        time.sleep(0.25)
        trigger("switch-ribbon")
        time.sleep(0.4)
        trigger("ribbon-scroll", "front")
        time.sleep(0.4)
        d2 = dump_ribbon("B1_ribbon2", args.shots, min_cols=2, expect_max_cols=2)
        run("B1", lambda: check_ribbon("B1 2栏", d2, 2))
        ordered_all = list(d2.get("ribbonOrderedIds") or [])
        orig_pinned = list(d2.get("ribbonPinnedIds") or [])
        frozen_b1 = list(d2.get("ribbonFrozenIds") or [])
        scrollable_b1 = list(d2.get("ribbonScrollableIds") or [])
        # B1b: 2 栏全量逐步滚动（覆盖每一个后台 App，逐站验证零重叠与滚动条同步）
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
        # B1c: 固定常驻左侧（置顶后向右滚动 +1，验证固定项留在第 1 位不被滚动走，测完还原）
        known_mw = dict(d2.get("knownMinWidths") or {})
        unpinned_cands = [eid for eid in ordered_all if eid not in orig_pinned]
        fit_unpinned = [eid for eid in unpinned_cands if (known_mw.get(eid) or 0) <= 680]
        if fit_unpinned:
            pin_target = fit_unpinned[-1]
            trigger("ribbon-pin", f"first:{pin_target}")
            time.sleep(0.45)
            trigger("ribbon-scroll", "1")
            time.sleep(0.5)
            d_pin = dump_ribbon("B1c_pin", args.shots, min_cols=2, expect_max_cols=2)
            def check_pin():
                got_vis = list(d_pin.get("ribbonIds") or [])
                got_frz = list(d_pin.get("ribbonFrozenIds") or [])
                print(f"  B1c 固定常驻+滚动: target={pin_target} off={d_pin.get('ribbonOffset')} frozen={got_frz} vis={got_vis}")
                assert got_frz and got_frz[0] == pin_target, f"期望 {pin_target} 常驻冻结，实际 {got_frz}"
                assert got_vis and got_vis[0] == pin_target, f"滚动后固定项被滚走了: {got_vis}"
                if len(ordered_all) >= 3:
                    assert d_pin.get("ribbonOffset") == 1, f"右侧未滚动: off={d_pin.get('ribbonOffset')}"
            run("B1c", check_pin)
            trigger("ribbon-scroll", "front")
            time.sleep(0.25)
            trigger("ribbon-pin", pin_target)  # 还原用户原有固定列表
            time.sleep(0.3)
        # B1d: 底部轨道自由拖拽重排（含无固定重排、跨边界自动 pin/unpin，测完还原原顺序与固定列表）
        orig_base_order = list(d2.get("ribbonBaseOrderIds") or [])
        if len(ordered_all) >= 3:
            def check_free_reorder():
                try:
                    trigger("ribbon-pin", "clear")
                    time.sleep(0.3)
                    d_clean = dump_ribbon("B1d_clean", None, min_cols=2, expect_max_cols=2)
                    cur_ord = list(d_clean.get("ribbonOrderedIds") or [])
                    assert len(cur_ord) >= 3, f"可排序实体不足: {cur_ord}"
                    fit_ord = [eid for eid in cur_ord if (known_mw.get(eid) or 0) <= 680]
                    drag_id = fit_ord[-1] if fit_ord else cur_ord[-1]
                    trigger("ribbon-reorder", f"{drag_id}:0")
                    time.sleep(0.45)
                    d_moved = dump_ribbon("B1d_reorder", args.shots, min_cols=2, expect_max_cols=2)
                    got_ord = list(d_moved.get("ribbonOrderedIds") or [])
                    got_base = list(d_moved.get("ribbonBaseOrderIds") or [])
                    assert got_ord and got_ord[0] == drag_id, f"自由拖到首位失败(不应弹回): got={got_ord}"
                    assert got_base and got_base[0] == drag_id, f"基础顺序未同步持久化: got={got_base}"
                    assert not (d_moved.get("ribbonPinnedIds") or []), "无固定区拖排不应自动锁定"
                    check_ribbon("B1d_无固定拖排", d_moved, 2)

                    # 跨固定/滚动边界拖入与拖出
                    pin_candidates = [eid for eid in got_ord[1:] if (known_mw.get(eid) or 0) <= 680]
                    pin_anchor = pin_candidates[0] if pin_candidates else got_ord[1]
                    trigger("ribbon-pin", f"first:{pin_anchor}")
                    time.sleep(0.35)
                    cross_candidates = [eid for eid in got_ord if eid != pin_anchor and (known_mw.get(eid) or 0) <= 680]
                    cross_id = cross_candidates[-1] if cross_candidates else got_ord[-1]
                    trigger("ribbon-reorder", f"{cross_id}:0")
                    time.sleep(0.45)
                    d_cross_in = dump_ribbon("B1d_cross_in", None, min_cols=2, expect_max_cols=2)
                    pinned_in = list(d_cross_in.get("ribbonPinnedIds") or [])
                    assert len(pinned_in) >= 2 and pinned_in[0] == cross_id and pin_anchor in pinned_in, (
                        f"拖入固定区应自动固定且保留 {pin_anchor}: pinned={pinned_in}"
                    )
                    out_idx = min(len(got_ord) - 1, 2)
                    trigger("ribbon-reorder", f"{cross_id}:{out_idx}")
                    time.sleep(0.45)
                    d_cross_out = dump_ribbon("B1d_cross_out", None, min_cols=2, expect_max_cols=2)
                    pinned_out = list(d_cross_out.get("ribbonPinnedIds") or [])
                    assert cross_id not in pinned_out and pinned_out == [pin_anchor], (
                        f"拖出固定区应自动解除 {cross_id}: pinned={pinned_out}"
                    )
                    vis_out = list(d_cross_out.get("ribbonVisibleIds") or [])
                    has_wide_out = any((known_mw.get(eid) or 0) > 680 for eid in vis_out)
                    check_ribbon("B1d_跨边界拖出", d_cross_out, 1 if has_wide_out else 2)
                finally:
                    trigger("ribbon-pin", "clear")
                    time.sleep(0.25)
                    for idx, eid_item in enumerate(orig_base_order):
                        trigger("ribbon-reorder", f"{eid_item}:{idx}")
                        time.sleep(0.1)
                    for pid_item in orig_pinned:
                        trigger("ribbon-pin", pid_item)
                        time.sleep(0.2)
                    trigger("ribbon-scroll", "front")
                    time.sleep(0.35)
                    dump_ribbon("B1d_restore", None, min_cols=2, expect_max_cols=2)
            run("B1d", check_free_reorder)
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

        # B2_equal3: 适配小屏 3 栏等宽的组合（微信 424 + FlClash 380 + 终端 240 <= 465）必须展开为严格 3 栏等宽且零重叠
        equal3_ids = ["app-wechat", "app-com-follow-clash", "app-com-apple-terminal"]
        if all(eid in alive for eid in equal3_ids):
            def check_equal3():
                try:
                    trigger("ribbon-pin", "clear")
                    time.sleep(0.3)
                    trigger("ribbon-pin", "app-wechat")
                    time.sleep(0.25)
                    trigger("ribbon-pin", "app-com-follow-clash")
                    time.sleep(0.25)
                    trigger("toggle-ribbon", "app-com-apple-terminal")
                    time.sleep(0.5)
                    de3 = dump_ribbon("B2_equal3", args.shots, min_cols=3, expect_max_cols=3)
                    check_ribbon("B2_equal3 3栏严格等宽", de3, 3)
                    assert de3.get("ribbonEffectiveColumns") == 3, f"期望 3 栏等宽，实际 eff={de3.get('ribbonEffectiveColumns')}"
                finally:
                    trigger("ribbon-pin", "clear")
                    time.sleep(0.25)
                    for pid_item in orig_pinned:
                        trigger("ribbon-pin", pid_item)
                        time.sleep(0.2)
                    trigger("ribbon-scroll", "front")
                    time.sleep(0.35)
                    dump_ribbon("B2_restore", None, min_cols=2, expect_max_cols=3)
            run("B2_equal3", check_equal3)
        def check_no_fake_minw():
            d_last = dump("B2b_minw", None)
            mw = d_last.get("knownMinWidths") or {}
            vmw = d_last.get("verifiedMinWidthsByBundleId") or {}
            print(f"  B2b minWidths={mw} verifiedByBundle={vmw}")
            bad = {k: v for k, v in mw.items() if v > 860 or v < 240}
            bad_v = {k: v for k, v in vmw.items() if v > 860 or v < 240}
            assert not bad and not bad_v, f"存在异常最小宽度: bad={bad} bad_v={bad_v}"
        run("B2b", check_no_fake_minw)
        trigger("set-ribbon-cols", "2")
        time.sleep(0.4)
        trigger("select-entity", "agent-claude")
        time.sleep(0.8)
        trigger("switch-focus")
        time.sleep(0.4)
        db = dump_until("B3_back_focus", args.shots, "Claude")
        run("B3", lambda: check_focus("B3", db, "Claude"))
    finally:
        print("C. 恢复空间模式与惰性归还 + C2 二次复切测速")
        trigger("switch-spatial")
        time.sleep(1.1)
        ds = dump("C_spatial", args.shots)
        # 退出有 0.18s 淡出动画；首次渲染空间视图时主线程忙，最多再等 3 秒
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
            # 「实时画面」风格下空间卡片本就会开画面流；只有「摘要」风格才要求为 0
            if ds.get("spatialDisplayStyle") != "livePreview":
                assert ds.get("activeStreamCount") == 0, f"摘要风格下不应有画面流：{ds.get('activeStreamCount')}"
            assert not hud, f"浮动面板残留: {hud}"
            assert l0 and l0[0]["owner"] == "MacStage"
        run("C", check_spatial)

        # C2: 空间 → 1 栏舞台二次复切（实测惰性保持尺寸后的复切收敛速度）
        re_eid = "agent-claude" if "agent-claude" in OWNER else "agent-antigravity"
        if ds.get("spatialCards"):
            alive_c2 = {c["id"] for c in ds.get("spatialCards", []) if c.get("windowCount", 0) > 0}
            for cand in ["agent-claude", "agent-antigravity", "app-com-apple-terminal", "app-wechat"]:
                if cand in alive_c2:
                    re_eid = cand
                    break
        trigger("select-entity", re_eid)
        time.sleep(0.15)
        t_re0 = time.time()
        trigger("switch-focus")
        d_re = dump_until("C2_reenter_1col", args.shots, OWNER.get(re_eid, "Claude"), timeout=6.0)
        reenter_sec = round(time.time() - t_re0, 2)
        print(f"  C2 二次复切耗时={reenter_sec}s timing={d_re.get('lastTileTiming', '')}")
        run("C2", lambda: check_focus("C2 二次复切", d_re, OWNER.get(re_eid, "Claude")))

        trigger("switch-spatial")
        time.sleep(0.9)
        ds_final = dump("C3_spatial_final", None)
        t_fin = time.time()
        while layer(ds_final, 3) and time.time() - t_fin < 3.0:
            time.sleep(0.25)
            ds_final = dump("C3_spatial_final", None)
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
    print("\n全部通过" + (f"（跳过未运行：{', '.join(skipped)}）" if skipped else ""))


if __name__ == "__main__":
    main()
