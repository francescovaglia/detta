#!/usr/bin/env python3
"""Rank the Thock soundpacks by harshness and install the softest into ~/Library/Sounds.

Why measured and not chosen by ear: "too hard" is a spectral fact. The score is the share of
energy above 3150 Hz in the first 60 ms (the transient), plus the spectral centroid. A slow
attack reads as a thud, a fast one as a click. Everything is then levelled to the same peak,
so switching sounds never changes how loud the app is.

    git clone https://github.com/kamillobinski/thock-soundpacks
    python3 scripts/pick_sounds.py path/to/thock-soundpacks [--list]
"""
import json
import math
import pathlib
import struct
import sys
import tempfile
import wave
import zipfile

PEAK = 0.32
BANDS = [120, 200, 320, 500, 800, 1250, 2000, 3150, 5000, 8000, 12000]
OUT = pathlib.Path.home() / "Library" / "Sounds"

# Chosen from the ranking below: the three least harsh, spread across pitch and length.
PICKS = {
    "Soft Pock": ("keyboard/topre/mechvibes/purple_hybrid_pbt", "57.wav"),
    "Soft Thud": ("keyboard/everglide/mechvibes/oreo", "20.wav"),
    "Soft Click": ("keyboard/alps/tplai/skcm_blue", "251.wav"),
}


def read(path):
    with wave.open(str(path)) as handle:
        params = handle.getparams()
        raw = handle.readframes(handle.getnframes())
    samples = list(struct.unpack(f"<{len(raw) // 2}h", raw))
    return params, samples


def goertzel(signal, rate, frequency):
    """Energy at one frequency. Enough to sample a spectrum without pulling in numpy."""
    k = 2 * math.cos(2 * math.pi * frequency / rate)
    s1 = s2 = 0.0
    for sample in signal:
        s0 = sample + k * s1 - s2
        s2, s1 = s1, s0
    return s1 * s1 + s2 * s2 - k * s1 * s2


def harshness(params, samples):
    mono = [s / 32768 for s in samples[:: params.nchannels]]
    head = mono[: int(0.06 * params.framerate)]
    energies = [goertzel(head, params.framerate, f) for f in BANDS]
    total = sum(energies) or 1e-9
    bright = sum(e for f, e in zip(BANDS, energies) if f >= 3150) / total
    centroid = sum(f * e for f, e in zip(BANDS, energies)) / total
    return bright, centroid


def unpack(repo, pack):
    zips = list((repo / pack).glob("*.zip"))
    if not zips:
        raise SystemExit(f"no soundpack zip under {pack}")
    target = pathlib.Path(tempfile.mkdtemp())
    with zipfile.ZipFile(zips[0]) as archive:
        archive.extractall(target)
    return target


def install(repo):
    OUT.mkdir(parents=True, exist_ok=True)
    for name, (pack, filename) in PICKS.items():
        params, samples = read(unpack(repo, pack) / filename)
        loudest = max(abs(s) for s in samples) or 1
        scale = PEAK * 32767 / loudest
        payload = b"".join(
            struct.pack("<h", int(max(-32768, min(32767, s * scale)))) for s in samples
        )
        with wave.open(str(OUT / f"{name}.wav"), "wb") as handle:
            handle.setnchannels(params.nchannels)
            handle.setsampwidth(params.sampwidth)
            handle.setframerate(params.framerate)
            handle.writeframes(payload)
        duration = len(samples) / params.nchannels / params.framerate * 1000
        print(f"{name:12} {pack.split('/')[-1]:22} {duration:5.0f} ms")


def rank(repo):
    rows = []
    for config in sorted(repo.glob("**/*.zip")):
        pack = config.parent.relative_to(repo)
        directory = unpack(repo, pack)
        meta = json.loads((directory / "config.json").read_text())
        for key in ("space", "default"):
            for filename in (meta["sounds"].get(key) or {}).get("down") or []:
                params, samples = read(directory / filename)
                bright, centroid = harshness(params, samples)
                rows.append((bright, centroid, str(pack), key, filename))
                break
    for bright, centroid, pack, key, filename in sorted(rows):
        print(f"{bright:6.3f} {centroid:6.0f}Hz  {pack:44} {key:8} {filename}")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    repository = pathlib.Path(sys.argv[1])
    rank(repository) if "--list" in sys.argv else install(repository)
