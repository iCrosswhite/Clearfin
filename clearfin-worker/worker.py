#!/usr/bin/env python3
"""
Clearfin scan worker. Runs on the Mac, in the background.

Polls the Clearfin server for movies queued with the "Process" button, pulls
each movie's audio, transcribes it locally with Whisper (on the Mac's GPU),
finds the words listed in profanity.txt, and sends them back as mutes.

Nothing connects *to* this Mac: it only makes requests out, so it can sleep or
change networks and simply resumes polling when it's back.
"""
import json
import os
import re
import sys
import tempfile
import time
import traceback
from pathlib import Path

import numpy as np
import requests

SERVER = os.environ.get("CLEARFIN_SERVER", "http://10.0.4.44:8099").rstrip("/")
HERE = Path(__file__).resolve().parent
WORDLIST = HERE / "profanity.txt"
MODEL = "mlx-community/whisper-large-v3-turbo"

CHUNK_SECONDS = 600
OVERLAP_SECONDS = 10

# Margins around each detected word. The server adds its own 0.25 s on both
# sides when it builds the file, so these are kept small.
PAD_BEFORE = 0.10
PAD_AFTER = 0.15
# Two hits closer together than this become one mute.
MERGE_GAP = 0.40


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


def load_patterns():
    patterns = []
    for line in WORDLIST.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            patterns.append(re.compile(rf"^(?:{line})$", re.I))
    return patterns


def normalise(word):
    return re.sub(r"[^a-z']", "", word.lower())


def report(item_id, percent, label):
    """Returns False if the job was cancelled on the server."""
    try:
        r = requests.post(f"{SERVER}/api/process/{item_id}/progress",
                          json={"percent": int(percent), "label": label}, timeout=10)
        return r.status_code != 410
    except requests.RequestException:
        return True


def download_audio(item_id, dest):
    with requests.get(f"{SERVER}/api/process/{item_id}/audio", stream=True, timeout=(10, 120)) as r:
        r.raise_for_status()
        total = 0
        with open(dest, "wb") as f:
            for chunk in r.iter_content(1 << 20):
                f.write(chunk)
                total += len(chunk)
    return total


def transcribe(item_id, audio_path):
    import mlx_whisper
    from mlx_whisper.audio import load_audio

    audio = load_audio(str(audio_path))
    sr = 16000
    total = len(audio) / sr
    words = []

    starts = list(range(0, max(1, int(total)), CHUNK_SECONDS))
    for i, cs in enumerate(starts):
        ce = min(total, cs + CHUNK_SECONDS + OVERLAP_SECONDS)
        first, last = i == 0, i == len(starts) - 1

        pct = 8 + 84 * (i / len(starts))
        if not report(item_id, pct, f"Transcribing ({int(cs // 60)}–{int(ce // 60)} min of {int(total // 60)})"):
            raise RuntimeError("cancelled")

        result = mlx_whisper.transcribe(
            audio[int(cs * sr):int(ce * sr)],
            path_or_hf_repo=MODEL,
            word_timestamps=True,
            language="en",
            condition_on_previous_text=False,
            verbose=None,
        )

        # Chunks overlap so a word on a boundary isn't cut in half; each chunk
        # owns the middle of the overlap so nothing is counted twice.
        lo = cs if first else cs + OVERLAP_SECONDS / 2
        hi = float("inf") if last else cs + CHUNK_SECONDS + OVERLAP_SECONDS / 2
        for seg in result["segments"]:
            for w in seg.get("words", []):
                start, end = w["start"] + cs, w["end"] + cs
                if lo <= start < hi:
                    words.append({"word": w["word"], "start": start, "end": end})
    return words


def detect(words):
    patterns = load_patterns()
    hits = []
    for w in words:
        n = normalise(w["word"])
        if n and any(p.match(n) for p in patterns):
            hits.append({"word": w["word"].strip().strip(".,!?\"'"), "start": w["start"], "end": w["end"]})

    merged = []
    for h in hits:
        if merged and h["start"] - merged[-1]["end"] < MERGE_GAP:
            merged[-1]["end"] = h["end"]
            merged[-1]["word"] += " " + h["word"]
        else:
            merged.append(dict(h))

    return [
        {"word": m["word"], "start": max(0.0, m["start"] - PAD_BEFORE), "end": m["end"] + PAD_AFTER}
        for m in merged
    ]


def process(job):
    item_id, name = job["item_id"], job.get("name") or job["item_id"]
    log(f"Scanning {name}")
    report(item_id, 1, "Fetching audio")

    with tempfile.TemporaryDirectory() as tmp:
        audio_path = Path(tmp) / "audio.wav"
        size = download_audio(item_id, audio_path)
        log(f"  audio: {size / 1e6:.0f} MB")

        started = time.time()
        words = transcribe(item_id, audio_path)
        log(f"  transcribed {len(words)} words in {time.time() - started:.0f}s")

    report(item_id, 95, "Finding profanity")
    detections = detect(words)
    log(f"  {len(detections)} mutes")

    r = requests.post(f"{SERVER}/api/process/{item_id}/complete", json={"detections": detections}, timeout=30)
    r.raise_for_status()
    log(f"  server added {r.json().get('added')}")


def main():
    log(f"Clearfin worker polling {SERVER}")
    while True:
        try:
            r = requests.get(f"{SERVER}/api/process/next", timeout=10)
            if r.status_code == 200:
                job = r.json()
                try:
                    process(job)
                except Exception as exc:
                    if str(exc) == "cancelled":
                        log("  cancelled")
                    else:
                        traceback.print_exc()
                        try:
                            requests.post(f"{SERVER}/api/process/{job['item_id']}/fail",
                                          json={"error": f"{type(exc).__name__}: {exc}"}, timeout=10)
                        except requests.RequestException:
                            pass
                continue
        except requests.RequestException:
            pass
        time.sleep(4)


if __name__ == "__main__":
    main()
