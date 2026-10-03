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
    """[(category, [word patterns])]. A multi-word line matches those words in a row."""
    patterns = []
    category = "profanity"
    for line in WORDLIST.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("[") and line.endswith("]"):
            category = line[1:-1].strip().lower()
            continue
        patterns.append((category, [re.compile(rf"^(?:{tok})$", re.I) for tok in line.split()]))
    return patterns


def normalise(word):
    return re.sub(r"[^a-z']", "", word.lower())


def report(item_id, percent, label, base="process"):
    """Returns False if the job was cancelled on the server."""
    try:
        r = requests.post(f"{SERVER}/api/{base}/{item_id}/progress",
                          json={"percent": int(percent), "label": label}, timeout=10)
        return r.status_code != 410
    except requests.RequestException:
        return True


def download_audio(item_id, dest, base="process"):
    with requests.get(f"{SERVER}/api/{base}/{item_id}/audio", stream=True, timeout=(10, 120)) as r:
        r.raise_for_status()
        total = 0
        with open(dest, "wb") as f:
            for chunk in r.iter_content(1 << 20):
                f.write(chunk)
                total += len(chunk)
    return total


def transcribe(item_id, audio_path, base="process"):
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
        if not report(item_id, pct, f"Transcribing ({int(cs // 60)}–{int(ce // 60)} min of {int(total // 60)})", base):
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
        for seg_index, seg in enumerate(result["segments"]):
            for w in seg.get("words", []):
                start, end = w["start"] + cs, w["end"] + cs
                if lo <= start < hi:
                    # `seg` identifies the sentence, for building the quote.
                    words.append({"word": w["word"], "start": start, "end": end, "seg": (i, seg_index), "p": w.get("probability", 1.0)})
    return words, audio


QUOTE_MIN_WORDS = 9
QUOTE_MAX_BEFORE = 14
QUOTE_MAX_AFTER = 14


def build_quote(words, first, last):
    """
    The line the word came from, with the flagged words wrapped in {{ }}.
    Starts from the whole sentence Whisper put it in, borrows neighbouring
    sentences if that's too short to judge the context, and trims to a
    readable length either side.
    """
    lo, hi = first, last
    seg = words[first]["seg"]
    while lo > 0 and words[lo - 1]["seg"] == seg:
        lo -= 1
    while hi < len(words) - 1 and words[hi + 1]["seg"] == seg:
        hi += 1

    while hi - lo + 1 < QUOTE_MIN_WORDS and (lo > 0 or hi < len(words) - 1):
        if lo > 0:
            lo -= 1
        if hi - lo + 1 < QUOTE_MIN_WORDS and hi < len(words) - 1:
            hi += 1

    lo = max(lo, first - QUOTE_MAX_BEFORE)
    hi = min(hi, last + QUOTE_MAX_AFTER)

    parts = []
    for idx in range(lo, hi + 1):
        text = words[idx]["word"].strip()
        if first <= idx <= last:
            core = text.rstrip(".,!?;:\"')…—-")
            text = "{{" + core + "}}" + text[len(core):]
        parts.append(text)
    quote = " ".join(parts)
    quote = quote.replace("}} {{", " ")
    return ("… " if lo > 0 else "") + quote + (" …" if hi < len(words) - 1 else "")


def detect(words):
    patterns = load_patterns()
    normalised = [normalise(w["word"]) for w in words]

    # (first word index, last word index, category)
    hits = []
    for i in range(len(words)):
        for category, toks in patterns:
            end = i + len(toks) - 1
            if end < len(words) and all(normalised[i + k] and toks[k].match(normalised[i + k]) for k in range(len(toks))):
                hits.append((i, end, category))
                break

    # Join hits that touch ("oh my" + "god"), keeping the stronger category.
    merged = []
    for first, last, category in hits:
        if merged and words[first]["start"] - words[merged[-1][1]]["end"] < MERGE_GAP and merged[-1][2] == category:
            merged[-1][1] = max(merged[-1][1], last)
        else:
            merged.append([first, last, category])

    detections = []
    for first, last, category in merged:
        matched = " ".join(words[k]["word"].strip().strip(".,!?\"'") for k in range(first, last + 1))
        detections.append({
            "word": matched,
            "category": category,
            "quote": build_quote(words, first, last),
            "confidence": round(min(words[k].get("p", 1.0) for k in range(first, last + 1)), 2),
            "match_start": words[first]["start"],
            "start": max(0.0, words[first]["start"] - PAD_BEFORE),
            "end": words[last]["end"] + PAD_AFTER,
        })
    return detections


# A find must be heard again, at about the same moment and with at least this
# confidence, when a short stretch around it is transcribed on its own.
VERIFY_MARGIN = 8.0
VERIFY_TOLERANCE = 2.0
VERIFY_MIN_CONFIDENCE = 0.4


def verify(item_id, audio, detections, base="process"):
    """
    DECISION (2026-10): Whisper sometimes invents words (typically a swear or
    "God") in loud action or music with no clear speech. On Civil War the
    long scan produced two "fuck"s that were never spoken. Those inventions
    don't survive a second listen: transcribe just a few seconds around each
    find and see whether the word comes back. Finds that don't confirm are
    sent as unverified, and start switched off.
    """
    import mlx_whisper

    sr = 16000
    patterns = load_patterns()
    total = len(audio) / sr
    for n, d in enumerate(detections):
        report(item_id, 92 + 6 * (n / max(1, len(detections))), f"Double-checking finds ({n + 1} of {len(detections)})", base)
        lo = max(0.0, d["match_start"] - VERIFY_MARGIN)
        hi = min(total, d["end"] + VERIFY_MARGIN)
        result = mlx_whisper.transcribe(
            audio[int(lo * sr):int(hi * sr)],
            path_or_hf_repo=MODEL,
            word_timestamps=True,
            language="en",
            condition_on_previous_text=False,
            verbose=None,
        )
        best = 0.0
        for seg in result["segments"]:
            for w in seg.get("words", []):
                if abs(w["start"] + lo - d["match_start"]) <= VERIFY_TOLERANCE:
                    word = normalise(w["word"])
                    if word and any(toks[0].match(word) for _, toks in patterns):
                        best = max(best, w.get("probability", 0.0))
        d["verified"] = best >= VERIFY_MIN_CONFIDENCE
        d["verify_confidence"] = round(best, 2)
    return detections


def process(job):
    item_id, name = job["item_id"], job.get("name") or job["item_id"]
    log(f"Scanning {name}")
    report(item_id, 1, "Fetching audio")

    with tempfile.TemporaryDirectory() as tmp:
        audio_path = Path(tmp) / "audio.wav"
        size = download_audio(item_id, audio_path)
        log(f"  audio: {size / 1e6:.0f} MB")

        started = time.time()
        words, audio = transcribe(item_id, audio_path)
        log(f"  transcribed {len(words)} words in {time.time() - started:.0f}s")

        report(item_id, 92, "Finding profanity")
        detections = detect(words)
        log(f"  {len(detections)} candidates; double-checking")
        detections = verify(item_id, audio, detections)
        log(f"  {sum(1 for d in detections if d['verified'])} confirmed, {sum(1 for d in detections if not d['verified'])} unverified")

    for d in detections:
        d.pop("match_start", None)

    r = requests.post(f"{SERVER}/api/process/{item_id}/complete", json={"detections": detections}, timeout=30)
    r.raise_for_status()
    log(f"  server added {r.json().get('added')}")


def audit(job):
    """
    DECISION (2026-10): listens to a movie's *finished* filtered copy and
    reports any word from the word list that is still audible. The scan plans
    mutes from the original; this is the direct proof that the result is clean.
    Hits are sent with their time in the copy; the server maps them back.
    """
    item_id = job["item_id"]
    log(f"Listening to the built copy of {item_id}")
    report(item_id, 1, "Fetching audio", "audit")

    with tempfile.TemporaryDirectory() as tmp:
        audio_path = Path(tmp) / "audio.wav"
        size = download_audio(item_id, audio_path, "audit")
        log(f"  audio: {size / 1e6:.0f} MB")

        words, audio = transcribe(item_id, audio_path, "audit")
        report(item_id, 92, "Finding profanity", "audit")
        detections = detect(words)
        log(f"  {len(detections)} words still audible; double-checking")
        detections = verify(item_id, audio, detections, "audit")

    hits = [{
        "word": d["word"],
        "category": d["category"],
        "quote": d["quote"],
        "copy_time": d["match_start"],
        "verified": d["verified"],
        "verify_confidence": d.get("verify_confidence"),
    } for d in detections]
    r = requests.post(f"{SERVER}/api/audit/{item_id}/complete", json={"hits": hits}, timeout=30)
    r.raise_for_status()
    log(f"  reported {len(hits)}")


def run_job(job, base, handler):
    try:
        handler(job)
    except Exception as exc:
        if str(exc) == "cancelled":
            log("  cancelled")
        else:
            traceback.print_exc()
            try:
                requests.post(f"{SERVER}/api/{base}/{job['item_id']}/fail",
                              json={"error": f"{type(exc).__name__}: {exc}"}, timeout=10)
            except requests.RequestException:
                pass


def main():
    log(f"Clearfin worker polling {SERVER}")
    while True:
        try:
            r = requests.get(f"{SERVER}/api/process/next", timeout=10)
            if r.status_code == 200:
                run_job(r.json(), "process", process)
                continue
            # Nothing to scan: any finished copies waiting to be listened to?
            r = requests.get(f"{SERVER}/api/audit-next", timeout=10)
            if r.status_code == 200:
                run_job(r.json(), "audit", audit)
                continue
        except requests.RequestException:
            pass
        time.sleep(4)


if __name__ == "__main__":
    main()
