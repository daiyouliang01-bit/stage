#!/usr/bin/env python3
"""聚焦模式切换延迟测量（开发构建）。

每次 select-entity 后用 lite 快照（只导出 JSON，不做主线程截图）轮询，
直到目标 App 窗口位于 L0[0] 且背景窗紧随其后，记录用时。
注意：调试接口每 200ms 轮询一次触发文件，测得值含平均约 100ms 的轮询误差。

用法：python3 scripts/measure_latency.py [轮数]
"""
import json
import os
import statistics
import sys
import time

STATE = "/tmp/macstage-verify-state.json"
OWNER = {
    "agent-antigravity": "Antigravity",
    "app-wechat": "微信",
    "agent-claude": "Claude",
    "app-com-apple-terminal": "终端",
    "app-com-apple-systempreferences": "系统设置",
}


def trigger(name, content=""):
    path = f"/tmp/macstage-{name}"
    with open(path + ".tmp", "w") as f:
        f.write(content)
    os.replace(path + ".tmp", path)


def lite():
    if os.path.exists(STATE):
        os.remove(STATE)
    trigger("dump-request", "lite")
    for _ in range(60):
        time.sleep(0.05)
        if os.path.exists(STATE) and os.path.getsize(STATE) > 10:
            try:
                with open(STATE) as f:
                    return json.load(f)
            except json.JSONDecodeError:
                continue
    return {}


def settled(d, owner):
    l0 = [g for g in d.get("onScreenGeometry", []) if g.get("layer") == 0]
    return len(l0) >= 2 and l0[0]["owner"] == owner and l0[1]["owner"] == "MacStage"


def main():
    rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 2
    trigger("switch-focus")
    time.sleep(2.0)
    d = lite()
    alive = [c["id"] for c in d.get("spatialCards", []) if c.get("windowCount", 0) > 0 and c["id"] in OWNER]
    results = {}
    for _ in range(rounds):
        for eid in alive:
            t0 = time.time()
            trigger("select-entity", eid)
            ok = False
            while time.time() - t0 < 6:
                d = lite()
                if settled(d, OWNER[eid]):
                    ok = True
                    break
                time.sleep(0.1)  # 轮询过密会给主线程加负载，反而拉高测得值
            dt = time.time() - t0
            results.setdefault(eid, []).append(dt if ok else float("inf"))
            print(f"  {eid:34s} {'%.2fs' % dt if ok else '超时'}   {d.get('lastTileTiming', '')}")
            time.sleep(0.4)
    print("\n中位数：")
    for eid, v in results.items():
        print(f"  {eid:34s} {statistics.median(v):.2f}s")
    trigger("switch-spatial")


if __name__ == "__main__":
    main()
