#!/usr/bin/env python3
"""生成 MacStage 64 秒产品介绍视频的温暖极简立体声氛围配乐与微交互音效。"""

import wave
import numpy as np

SR = 48_000
DURATION = 64.0
N = int(SR * DURATION)
OUT_PATH = "/tmp/macstage-promo-audio.wav"


def smooth_fade(t: np.ndarray, start: float, end: float, fade_in: float, fade_out: float) -> np.ndarray:
    env = np.zeros_like(t)
    mask = (t >= start) & (t < end)
    tm = t[mask]
    e = np.ones_like(tm)
    if fade_in > 0:
        fi = np.clip((tm - start) / fade_in, 0.0, 1.0)
        e *= 0.5 - 0.5 * np.cos(np.pi * fi)
    if fade_out > 0:
        fo = np.clip((end - tm) / fade_out, 0.0, 1.0)
        e *= 0.5 - 0.5 * np.cos(np.pi * fo)
    env[mask] = e
    return env


def main() -> None:
    t = np.arange(N, dtype=np.float64) / SR
    audio = np.zeros((N, 2), dtype=np.float64)

    # 90 BPM，每 4 秒切换一个和弦（36s 共 9 小节），温暖克制科技感
    # Fmaj9 -> Dm9 -> Bbmaj7 -> C6(9)
    chords = [
        ("Fmaj9",  87.31, [174.61, 220.00, 261.63, 329.63, 392.00]),
        ("Dm9",    73.42, [146.83, 220.00, 261.63, 329.63, 349.23]),
        ("Bbmaj7", 116.54, [174.61, 233.08, 293.66, 349.23, 440.00]),
        ("C6(9)",  65.41, [196.00, 261.63, 329.63, 440.00, 587.33]),
    ]

    bar_len = 4.0
    num_bars = int(DURATION / bar_len)

    # 1. 暖色 Pad 铺底 + 轻柔 Sub-bass
    for i in range(num_bars):
        _, bass_f, freqs = chords[i % len(chords)]
        start = i * bar_len
        end = min(DURATION, (i + 1) * bar_len + 0.65)
        env = smooth_fade(t, start, end, fade_in=0.65, fade_out=0.65)

        # Sub-bass 轻柔呼吸
        bass_wave = 0.22 * np.sin(2.0 * np.pi * bass_f * t) + 0.05 * np.sin(2.0 * np.pi * bass_f * 2.0 * t)
        audio[:, 0] += bass_wave * env * 0.45
        audio[:, 1] += bass_wave * env * 0.45

        # 轻微 detune 立体声 Pad
        pad_l = np.zeros(N, dtype=np.float64)
        pad_r = np.zeros(N, dtype=np.float64)
        for idx, f in enumerate(freqs):
            det_l = 1.0 - 0.0035 - idx * 0.0004
            det_r = 1.0 + 0.0035 + idx * 0.0004
            ph_l = 0.4 * idx
            ph_r = 0.9 * idx
            w_l = (0.18 * np.sin(2.0 * np.pi * f * det_l * t + ph_l)
                   + 0.045 * np.sin(2.0 * np.pi * f * 2.0 * det_l * t + ph_l)
                   + 0.015 * np.sin(2.0 * np.pi * f * 3.0 * det_l * t))
            w_r = (0.18 * np.sin(2.0 * np.pi * f * det_r * t + ph_r)
                   + 0.045 * np.sin(2.0 * np.pi * f * 2.0 * det_r * t + ph_r)
                   + 0.015 * np.sin(2.0 * np.pi * f * 3.0 * det_r * t))
            pad_l += w_l
            pad_r += w_r

        pad_scale = 0.14 / max(1, len(freqs) * 0.45)
        audio[:, 0] += pad_l * env * pad_scale
        audio[:, 1] += pad_r * env * pad_scale

    # 2. 玻璃感分解琶音（每 0.667s 一枚）
    step = 2.0 / 3.0
    arp_idx = 0
    pos = 0.35
    while pos < DURATION - 1.4:
        bar_i = int(pos // bar_len) % len(chords)
        freqs = chords[bar_i][2]
        pattern = [0, 2, 4, 3, 1, 2, 4, 2]
        f = freqs[pattern[arp_idx % len(pattern)] % len(freqs)]
        if (16.0 <= pos < 38.5) or (52.0 <= pos < 58.0):
            # 舞台与性能展示段轻微提亮八度交替
            if arp_idx % 4 == 2:
                f *= 2.0

        s_idx = int(pos * SR)
        seg_len = min(int(1.6 * SR), N - s_idx)
        if seg_len > 0:
            lt = np.arange(seg_len, dtype=np.float64) / SR
            attack = np.clip(lt / 0.014, 0.0, 1.0)
            decay = np.exp(-lt * 4.4)
            note = attack * decay * (
                0.82 * np.sin(2.0 * np.pi * f * lt)
                + 0.18 * np.sin(2.0 * np.pi * f * 2.0 * lt) * np.exp(-lt * 8.0)
            )
            pan = 0.5 + 0.28 * np.sin(arp_idx * 1.15)
            amp = 0.095
            audio[s_idx : s_idx + seg_len, 0] += note * amp * (1.0 - pan) * 1.4
            audio[s_idx : s_idx + seg_len, 1] += note * amp * pan * 1.4
        pos += step
        arp_idx += 1

    # 3. 场景切点轻柔微光 Shimmer Chime（10 幕切点）
    shimmer_times = [
        (0.20, 783.99),   # G5
        (5.00, 659.25),   # E5
        (10.00, 880.00),  # A5
        (16.00, 987.77),  # B5
        (24.00, 1046.50), # C6
        (31.00, 1174.66), # D6
        (39.00, 987.77),  # B5
        (46.00, 880.00),  # A5
        (52.00, 1046.50), # C6
        (58.00, 1174.66), # D6
    ]
    for st, sf in shimmer_times:
        s_idx = int(st * SR)
        seg_len = min(int(1.2 * SR), N - s_idx)
        if seg_len > 0:
            lt = np.arange(seg_len, dtype=np.float64) / SR
            env = np.clip(lt / 0.012, 0.0, 1.0) * np.exp(-lt * 4.8)
            chime = env * (
                0.70 * np.sin(2.0 * np.pi * sf * lt)
                + 0.30 * np.sin(2.0 * np.pi * sf * 1.5 * lt) * np.exp(-lt * 7.0)
            ) * 0.065
            audio[s_idx : s_idx + seg_len, 0] += chime * 0.92
            audio[s_idx : s_idx + seg_len, 1] += chime * 1.08

    # 4. UI 轻触音（栏数切换、拖排落位、单击冰蓝、双击置顶双音、Dock 弹出与让位、弹窗收敛、性能条展开）
    ui_clicks = [
        (18.50, 0.42, 620.0),
        (21.00, 0.58, 620.0),
        (28.40, 0.50, 660.0),
        (32.20, 0.40, 680.0),
        (34.30, 0.44, 740.0),
        (34.52, 0.44, 880.0),
        (40.15, 0.36, 600.0),
        (43.25, 0.38, 720.0),
        (48.10, 0.50, 760.0),
        (52.35, 0.52, 640.0),
    ]
    for ct, pan, base_f in ui_clicks:
        s_idx = int(ct * SR)
        seg_len = min(int(0.09 * SR), N - s_idx)
        if seg_len > 0:
            lt = np.arange(seg_len, dtype=np.float64) / SR
            f_sweep = base_f * np.exp(-lt * 16.0) + 260.0
            phase = 2.0 * np.pi * np.cumsum(f_sweep) / SR
            tick = np.clip(lt / 0.003, 0.0, 1.0) * np.exp(-lt * 55.0) * np.sin(phase) * 0.11
            audio[s_idx : s_idx + seg_len, 0] += tick * (1.0 - pan * 0.4)
            audio[s_idx : s_idx + seg_len, 1] += tick * (0.6 + pan * 0.4)

    # 总线开头 1.2s 淡入，结尾 2.2s 淡出，柔和饱和限幅
    master_env = np.ones(N, dtype=np.float64)
    fi_n = int(1.2 * SR)
    fo_n = int(2.2 * SR)
    master_env[:fi_n] = 0.5 - 0.5 * np.cos(np.pi * np.linspace(0.0, 1.0, fi_n))
    master_env[-fo_n:] = 0.5 - 0.5 * np.cos(np.pi * np.linspace(1.0, 0.0, fo_n))
    audio *= master_env[:, None]

    audio = np.tanh(audio * 1.15)
    peak = np.max(np.abs(audio))
    if peak > 1e-6:
        audio = audio * (0.68 / peak)

    pcm = np.clip(audio * 32767.0, -32767.0, 32767.0).astype("<i2")
    with wave.open(OUT_PATH, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(SR)
        wf.writeframes(pcm.tobytes())
    print(f"Generated {OUT_PATH}: {DURATION:.1f}s @ {SR}Hz stereo, peak={np.max(np.abs(audio)):.3f}")


if __name__ == "__main__":
    main()
