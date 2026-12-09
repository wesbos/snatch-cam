#!/usr/bin/env python3
"""A/V sync check for a take that recorded a flash+beep test video (see scripts/make-avsync.sh).

Finds each white flash in a video file and each 1 kHz beep onset in an audio file (both relative to the take's t0,
since every file starts at t0), pairs them, and prints the offset per pair. Positive = audio after video.

usage: av-sync.py TAKE_DIR [--video SCREEN.mov] [--audio SYSTEM.wav] [--audio MIC.wav ...]
"""
import subprocess, sys, pathlib
import numpy as np

def flashes(path, fps_hint=None):
    w, h = 32, 18
    p = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-vf", f"scale={w}:{h},format=gray", "-f", "rawvideo", "-"],
                       capture_output=True, check=True)
    frames = np.frombuffer(p.stdout, np.uint8).reshape(-1, h * w).mean(1)
    rate = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=r_frame_rate",
                           "-of", "csv=p=0", str(path)], capture_output=True, text=True).stdout.strip()
    num, den = (int(x) for x in rate.split("/"))
    fps = num / den
    thr = (frames.max() + frames.min()) / 2
    on = np.flatnonzero((frames[1:] > thr) & (frames[:-1] <= thr)) + 1
    return on / fps, fps, frames.max() - frames.min()

def read_wav(path):
    d = pathlib.Path(path).read_bytes()
    i = d.index(b"fmt "); fmt = int.from_bytes(d[i+8:i+10], "little"); ch = int.from_bytes(d[i+10:i+12], "little")
    sr = int.from_bytes(d[i+12:i+16], "little"); bits = int.from_bytes(d[i+22:i+24], "little")
    j = d.index(b"data"); raw = d[j+8:]
    if fmt == 3:
        x = np.frombuffer(raw[:len(raw)//(4*ch)*4*ch], "<f4").reshape(-1, ch)
    else:
        b = np.frombuffer(raw[:len(raw)//(3*ch)*3*ch], np.uint8).reshape(-1, ch, 3).astype(np.int32)
        x = ((b[..., 0] | (b[..., 1] << 8) | (b[..., 2] << 16)) << 8 >> 8) / 8388608.0
    return x.mean(1), sr

def beeps(path, freq=1000):
    x, sr = read_wav(path)
    t = np.arange(len(x)) / sr
    env = np.abs(np.convolve(x * np.exp(-2j * np.pi * freq * t), np.ones(sr // 1000) / (sr // 1000), "same"))
    peak = np.percentile(env, 99.9)
    if peak < 1e-4:
        return np.array([]), peak
    thr = peak * 0.3
    on = np.flatnonzero((env[1:] > thr) & (env[:-1] <= thr)) + 1
    keep = [o for k, o in enumerate(on) if k == 0 or o - on[k-1] > sr // 2]
    return np.array(keep) / sr, peak

def main():
    args = sys.argv[1:]
    take = pathlib.Path(args.pop(0))
    video, audios = "SCREEN.mov", []
    while args:
        a = args.pop(0)
        if a == "--video": video = args.pop(0)
        elif a == "--audio": audios.append(args.pop(0))
    audios = audios or ["SYSTEM.wav", "MIC.wav"]
    v, fps, contrast = flashes(take / video)
    print(f"{video}: {len(v)} flashes at {fps:.3f} fps (contrast {contrast:.0f})")
    for a in audios:
        if not (take / a).exists(): continue
        b, level = beeps(take / a)
        if len(b) == 0:
            print(f"  {a}: no beeps heard"); continue
        offs = []
        for t in v:
            k = np.argmin(np.abs(b - t))
            if abs(b[k] - t) < 0.4: offs.append((b[k] - t) * 1000)
        offs = np.array(offs)
        if len(offs) == 0:
            print(f"  {a}: {len(b)} beeps but none within 400 ms of a flash"); continue
        print(f"  {a}: {len(offs)} pairs  audio−video = median {np.median(offs):+.1f} ms  "
              f"(min {offs.min():+.1f}, max {offs.max():+.1f}, first {offs[0]:+.1f}, last {offs[-1]:+.1f}); one frame = {1000/fps:.1f} ms")

main()
