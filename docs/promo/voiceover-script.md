# MacStage 产品介绍视频脚本（64 秒 · 10 幕 · 1920×1080）

- **定位**：纯原生 macOS（SwiftUI + AppKit）桌面与 AI Agent 工作台
- **成片路径**：`docs/promo/macstage-intro.mp4`
- **字幕文件**：`docs/promo/macstage-intro.srt`
- **隐私准则**：遵循 ADR-0002，完全本地离线合成，不含任何真实账号、邮箱、聊天内容或本机路径。

## 分镜与配音文案

| 时间 | 画面幕次 | 画面内容 | 推荐中文旁白（可选配音） |
| :--- | :--- | :--- | :--- |
| `0:00–0:05` | 1. 开场定调 | 暗夜星云背景下 `MacStage` 图标与主标题浮现 | MacStage，纯原生 macOS 桌面与 AI Agent 工作台。 |
| `0:05–0:10` | 2. 痛点破局 | 杂乱重叠窗口随交互吸附归位成 `3×2` 舞台矩阵 | 告别频繁切屏，把多个应用和 Agent 一键收拢到同一桌面舞台。 |
| `0:10–0:16` | 3. 空间模式 | 空间卡片墙、居中匀速跑马灯、6 张脱敏工作卡 | 在空间模式下，用高密度卡片墙与居中状态条一眼掌握全局进展。 |
| `0:16–0:24` | 4. 统一舞台 | 1 栏聚焦（含中转篮）丝滑切换至 2 栏、3 栏严格等宽真窗 | 切入统一舞台，一、二、三栏真实窗口严格等宽零重叠，直接同屏操控。 |
| `0:24–0:31` | 5. 顶栏与底栏 | 实时本地额度/速度双跑马灯（无固定冗余）+ `40pt` 纯图标应用键与自由拖排底栏 | 顶栏直读本地订阅额度与输出速度，底栏支持应用直达与自由拖拽排序。 |
| `0:31–0:39` | 6. 双击置顶流光与双色光标 | 单击冰蓝选中 → 双击暖金 GPU 流光置顶排第 1 位 + 2 栏左锁右滚实效 | 底栏单击冰蓝即选，双击暖金流光置顶排第一、锁住左侧不移走。 |
| `0:39–0:46` | 7. 程序坞接管（方案 A） | 点击 `dock.rectangle` 展开 `5×2` Dock 网格 + 未开常用图标开窗自动让位 | 只读接管系统程序坞常用应用，零系统副作用，开窗后快捷图标自动让位。 |
| `0:46–0:52` | 8. 看图弹窗避让与背景细节 | 看图弹窗先缩后移收敛至上下栏之间 + QuickLook 避让 + 可选上下栏动态背景 | 预览大图智能收敛至上下栏之间不遮挡关闭键，背景封底且支持按需开启动态栏。 |
| `0:52–0:58` | 9. 轻量化性能实测 | 真机 `PID 25053 vs 45747` 对比条逐行展开 + `369 passed` 单测徽章 | 三阶段深度优化后，后台静默 CPU 降至 0.1%–1.7%，内存降到 75.7 MB。 |
| `0:58–1:04` | 10. 双主题收尾 | `Dusk 暗夜 / Dawn 晨光` 对比滑扫 + 4 枚隐私信任徽章收尾 | 支持暗夜与晨光双主题，零外传本地守护，让桌面成为你的指挥台。 |

## 本地重渲染命令

```bash
# 1. 生成 64 秒立体声轻氛围配乐与微交互音效
python3 scripts/generate_promo_audio.py

# 2. 编译离线渲染器（CommandLineTools 环境下需指定 MacOSX26.5.sdk）
SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk swiftc -O -target arm64-apple-macosx14.0 \
  scripts/render_promo.swift -o /tmp/render_promo \
  -framework AppKit -framework CoreGraphics -framework CoreText -framework Accelerate -framework Foundation

# 3. 合成最终 1080p MP4
/tmp/render_promo --root . | \
ffmpeg -y \
  -stream_loop -1 -i macos-app/Resources/bg-dusk.mp4 \
  -f rawvideo -pixel_format bgra -video_size 1920x1080 -framerate 30 -i - \
  -i /tmp/macstage-promo-audio.wav \
  -filter_complex "[0:v]scale=1920:1080:force_original_aspect_ratio=increase,crop=1920:1080,fps=30,eq=brightness=-0.05:saturation=1.06[bg];[bg][1:v]overlay=0:0:shortest=1:eof_action=endall,format=yuv420p[v]" \
  -map "[v]" -map 2:a:0 -t 64.0 \
  -c:v libx264 -preset medium -crf 21 -movflags +faststart \
  -c:a aac -b:a 192k -ar 48000 -ac 2 \
  docs/promo/macstage-intro.mp4
```
