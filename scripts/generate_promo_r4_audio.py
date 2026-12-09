#!/usr/bin/env python3
"""Generate a warm Apple-Keynote-style 52s 48kHz stereo soundtrack & UI micro-SFX for Stage Round 4."""

import wave
import numpy as np

SR = 48_000
DURATION = 52.0
N = int(SR * DURATION)
OUT_PATH = "/tmp/stage-promo-r4-audio.wav"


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


def add_shimmer(audio: np.ndarray, start: float, freq: float, amp: float = 0.070, pan: float = 0.5) -> None:
    s_idx = int(start * SR)
    seg_len = min(int(1.25 * SR), N - s_idx)
    if seg_len <= 0 or s_idx < 0:
        return
    lt = np.arange(seg_len, dtype=np.float64) / SR
    env = np.clip(lt / 0.012, 0.0, 1.0) * np.exp(-lt * 4.2)
    wave_sig = env * (
        0.68 * np.sin(2.0 * np.pi * freq * lt)
        + 0.24 * np.sin(2.0 * np.pi * freq * 1.5 * lt) * np.exp(-lt * 6.5)
        + 0.08 * np.sin(2.0 * np.pi * freq * 2.0 * lt) * np.exp(-lt * 9.0)
    ) * amp
    audio[s_idx : s_idx + seg_len, 0] += wave_sig * (1.15 - 0.3 * pan)
    audio[s_idx : s_idx + seg_len, 1] += wave_sig * (0.85 + 0.3 * pan)


def add_click(audio: np.ndarray, start: float, base_f: float = 680.0, pan: float = 0.5, amp: float = 0.105) -> None:
    s_idx = int(start * SR)
    seg_len = min(int(0.085 * SR), N - s_idx)
    if seg_len <= 0 or s_idx < 0:
        return
    lt = np.arange(seg_len, dtype=np.float64) / SR
    f_sweep = base_f * np.exp(-lt * 15.0) + 270.0
    phase = 2.0 * np.pi * np.cumsum(f_sweep) / SR
    tick = np.clip(lt / 0.0025, 0.0, 1.0) * np.exp(-lt * 52.0) * np.sin(phase) * amp
    audio[s_idx : s_idx + seg_len, 0] += tick * (1.0 - pan * 0.35)
    audio[s_idx : s_idx + seg_len, 1] += tick * (0.65 + pan * 0.35)


def main() -> None:
    t = np.arange(N, dtype=np.float64) / SR
    audio = np.zeros((N, 2), dtype=np.float64)

    # 92 BPM warm uplifting progression: Fmaj9 -> Dm9 -> Bbmaj7 -> C6(9), resolving on Fmaj9
    chords = [
        ("Fmaj9",  87.31, [174.61, 220.00, 261.63, 329.63, 392.00]),
        ("Dm9",    73.42, [146.83, 220.00, 261.63, 329.63, 349.23]),
        ("Bbmaj7", 116.54, [174.61, 233.08, 293.66, 349.23, 440.00]),
        ("C6(9)",  65.41, [196.00, 261.63, 329.63, 440.00, 587.33]),
    ]

    bar_len = 4.0
    num_bars = int(np.ceil(DURATION / bar_len))

    # 1. Lush warm stereo Liquid-Glass Pad + breathing sub-bass
    for i in range(num_bars):
        chord_idx = 0 if i == num_bars - 1 else (i % len(chords))
        _, bass_f, freqs = chords[chord_idx]
        start = i * bar_len
        end = min(DURATION, (i + 1) * bar_len + 0.70)
        env = smooth_fade(t, start, end, fade_in=0.65, fade_out=0.70)

        # Gentle mid-section energy lift across Acts 3-7 (11.5s..47.0s)
        lift = 1.0 + 0.16 * smooth_fade(t, 11.5, 47.0, 1.5, 1.5)
        bass = (0.21 * np.sin(2.0 * np.pi * bass_f * t) + 0.045 * np.sin(4.0 * np.pi * bass_f * t)) * env * lift
        audio[:, 0] += bass * 0.44
        audio[:, 1] += bass * 0.44

        pad_l = np.zeros(N, dtype=np.float64)
        pad_r = np.zeros(N, dtype=np.float64)
        for idx, f in enumerate(freqs):
            det_l = 1.0 - 0.0032 - idx * 0.00035
            det_r = 1.0 + 0.0032 + idx * 0.00035
            ph_l = 0.45 * idx
            ph_r = 0.95 * idx
            pad_l += (
                0.18 * np.sin(2.0 * np.pi * f * det_l * t + ph_l)
                + 0.042 * np.sin(4.0 * np.pi * f * det_l * t + ph_l)
                + 0.012 * np.sin(6.0 * np.pi * f * det_l * t)
            )
            pad_r += (
                0.18 * np.sin(2.0 * np.pi * f * det_r * t + ph_r)
                + 0.042 * np.sin(4.0 * np.pi * f * det_r * t + ph_r)
                + 0.012 * np.sin(6.0 * np.pi * f * det_r * t)
            )
        scale = 0.145 / max(1.0, len(freqs) * 0.45)
        audio[:, 0] += pad_l * env * lift * scale
        audio[:, 1] += pad_r * env * lift * scale

    # 2. Silky crystalline glass pluck arpeggio (0.5s pulse)
    step = 0.50
    pattern = [0, 2, 4, 3, 1, 2, 4, 2]
    arp_i = 0
    pos = 0.40
    while pos < DURATION - 2.2:
        bar_i = int(pos // bar_len) % len(chords)
        freqs = chords[bar_i][2]
        f = freqs[pattern[arp_i % len(pattern)] % len(freqs)]
        if (11.5 <= pos < 25.5) or (33.5 <= pos < 46.5):
            if arp_i % 4 == 2:
                f *= 2.0

        s_idx = int(pos * SR)
        seg_len = min(int(1.4 * SR), N - s_idx)
        if seg_len > 0:
            lt = np.arange(seg_len, dtype=np.float64) / SR
            note = np.clip(lt / 0.011, 0.0, 1.0) * np.exp(-lt * 4.8) * (
                0.80 * np.sin(2.0 * np.pi * f * lt)
                + 0.20 * np.sin(4.0 * np.pi * f * lt) * np.exp(-lt * 8.5)
            )
            pan = 0.5 + 0.28 * np.sin(arp_i * 1.1)
            amp = 0.085 if pos < 47.0 else 0.055
            audio[s_idx : s_idx + seg_len, 0] += note * amp * (1.0 - pan) * 1.4
            audio[s_idx : s_idx + seg_len, 1] += note * amp * pan * 1.4
        pos += step
        arp_i += 1

    # 3. Soft rhythmic brushed pulse during showcase acts (11.5s..46.5s)
    pulse_t = 12.0
    while pulse_t < 46.5:
        s_idx = int(pulse_t * SR)
        seg_len = min(int(0.14 * SR), N - s_idx)
        if seg_len > 0:
            lt = np.arange(seg_len, dtype=np.float64) / SR
            f_drop = 115.0 * np.exp(-lt * 22.0) + 48.0
            kick = np.clip(lt / 0.004, 0.0, 1.0) * np.exp(-lt * 24.0) * np.sin(2.0 * np.pi * np.cumsum(f_drop) / SR) * 0.095
            audio[s_idx : s_idx + seg_len, 0] += kick
            audio[s_idx : s_idx + seg_len, 1] += kick
        pulse_t += 1.0

    # 4. Exact 8-Act Shimmer Chimes
    act_chimes = [
        (0.15, 783.99, 0.50),  # Act 1 Title (G5)
        (5.50, 659.25, 0.45),  # Act 2 1-Col Focus (E5)
        (11.50, 880.00, 0.55), # Act 3 3-Col Zero Overlap (A5)
        (18.50, 987.77, 0.50), # Act 4 Auto-Adopt (B5)
        (25.50, 1046.50, 0.48),# Act 5 44pt Liquid Glass Chrome (C6)
        (33.50, 1174.66, 0.52),# Act 6 0.0pt Zero-Drift Spatial<->Stage (D6)
        (41.00, 1046.50, 0.50),# Act 7 Proofs & Perf Bento (C6)
        (47.00, 783.99, 0.50), # Act 8 Closing Hero (G5)
    ]
    for st, sf, pan in act_chimes:
        add_shimmer(audio, st, sf, amp=0.072, pan=pan)

    # 5. Synchronized Tactile UI Clicks (snap, auto-adopt, bar highlight, mode switches, counters)
    clicks = [
        (7.20, 640.0, 0.45),   # Clutter snaps into 1-col
        (14.20, 720.0, 0.55),  # 6pt gutter & Calculator highlight
        (20.60, 760.0, 0.50),  # Calculator cold-launch adopted!
        (20.82, 920.0, 0.52),  # Adoption settle confirmation chime
        (29.50, 680.0, 0.48),  # Bottom rail focus highlight
        (34.90, 660.0, 0.38),  # Hero switch -> 2-col
        (36.30, 720.0, 0.42),  # Hero switch -> 3-col
        (37.70, 780.0, 0.46),  # Hero switch -> Dusk 3-col
        (39.10, 880.0, 0.50),  # Hero switch -> Dusk Spatial (0.0pt drift!)
        (42.00, 740.0, 0.50),  # Bento metrics pop
    ]
    for ct, bf, pan in clicks:
        add_click(audio, ct, base_f=bf, pan=pan)

    # Master envelope: 1.0s fade-in, 2.4s fade-out, warm soft-clip
    master_env = np.ones(N, dtype=np.float64)
    fi_n = int(1.0 * SR)
    fo_n = int(2.4 * SR)
    master_env[:fi_n] = 0.5 - 0.5 * np.cos(np.pi * np.linspace(0.0, 1.0, fi_n))
    master_env[-fo_n:] = 0.5 - 0.5 * np.cos(np.pi * np.linspace(1.0, 0.0, fo_n))
    audio *= master_env[:, None]

    audio = np.tanh(audio * 1.15)
    peak = np.max(np.abs(audio))
    if peak > 1e-6:
        audio = audio * (0.72 / peak)

    pcm = np.clip(audio * 32767.0, -32767.0, 32767.0).astype("<i2")
    with wave.open(OUT_PATH, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(SR)
        wf.writeframes(pcm.tobytes())
    print(f"Generated {OUT_PATH}: {DURATION:.1f}s @ {SR}Hz stereo, peak={np.max(np.abs(audio)):.3f}")


if __name__ == "__main__":
    main()
