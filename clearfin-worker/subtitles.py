"""
Reads a movie's subtitles into cues: [(start_seconds, end_seconds, text)].

Blu-ray subtitles are pictures, not text, so those are drawn onto a black
frame (ffmpeg) and read back with Apple's built-in text recognition (the small
`ocr` program built from ocr/ocr.swift). Text subtitles (.srt) are just parsed.
"""
import html
import json
import re
import subprocess
import tempfile
from pathlib import Path

import requests

HERE = Path(__file__).resolve().parent
OCR_BIN = HERE / "ocr" / "ocr"
FRAME_RATE = 5          # frames per second the subtitle track is sampled at
OCR_BATCH = 400


def fetch(server, item_id, dest):
    """Downloads the movie's English subtitles to `dest`. Returns "sup", "srt", or None if it has none."""
    with requests.get(f"{server}/api/process/{item_id}/subtitles", stream=True, timeout=(10, 600)) as r:
        if r.status_code == 404:
            return None
        r.raise_for_status()
        with open(dest, "wb") as f:
            for chunk in r.iter_content(1 << 20):
                f.write(chunk)
        return r.headers.get("X-Subtitle-Kind", "srt")


def clean(text):
    text = re.sub(r"\{\\[^}]*\}", "", text)          # {\an8} style codes
    text = re.sub(r"<[^>]+>", "", text)              # <i> tags
    text = html.unescape(text)
    return re.sub(r"\s+", " ", text).strip()


def srt_cues(path):
    cues = []
    stamp = r"(\d+):(\d+):(\d+)[,.](\d+)"
    for block in re.split(r"\n\s*\n", Path(path).read_text(errors="replace").replace("\r", "")):
        lines = block.strip().split("\n")
        for n, line in enumerate(lines):
            m = re.match(stamp + r"\s*-->\s*" + stamp, line)
            if m:
                g = [int(x) for x in m.groups()]
                start = g[0] * 3600 + g[1] * 60 + g[2] + g[3] / 1000
                end = g[4] * 3600 + g[5] * 60 + g[6] + g[7] / 1000
                text = clean(" ".join(lines[n + 1:]))
                if text:
                    cues.append((start, end, text))
                break
    return cues


def sup_cues(path, duration, progress=lambda fraction, label: None):
    """Picture subtitles -> cues, by drawing each change and reading it."""
    with tempfile.TemporaryDirectory() as tmp:
        progress(0.0, "Drawing subtitles")
        proc = subprocess.run(
            ["ffmpeg", "-nostdin", "-hide_banner", "-v", "info",
             "-f", "lavfi", "-i", f"color=c=black:s=1920x1080:r={FRAME_RATE}:d={int(duration) + 5}",
             # -copyts: otherwise ffmpeg slides the track so its first line is
             # at 0:00, putting every line early by however long the film runs
             # before it (56 s on The Sandlot).
             "-copyts", "-i", str(path),
             "-filter_complex", "[0][1]overlay=shortest=1,format=gray,mpdecimate=hi=512:lo=128:frac=0.1,showinfo",
             "-vsync", "vfr", f"{tmp}/%06d.png"],
            capture_output=True, text=True, timeout=3600,
        )
        times = [float(m.group(1)) for m in re.finditer(r"pts_time:([\d.]+)", proc.stderr)]
        files = sorted(Path(tmp).glob("*.png"))
        if not files or len(files) != len(times):
            # showinfo lines and written frames should pair up one to one.
            times = times[:len(files)]
        texts = []
        for i in range(0, len(files), OCR_BATCH):
            progress(i / max(1, len(files)), "Reading subtitles")
            batch = files[i:i + OCR_BATCH]
            out = subprocess.run([str(OCR_BIN), *map(str, batch)], capture_output=True, text=True, timeout=1800)
            found = {}
            for line in out.stdout.splitlines():
                try:
                    d = json.loads(line)
                    found[d["file"]] = d["text"]
                except (ValueError, KeyError):
                    pass
            texts.extend(found.get(str(f), "") for f in batch)

    cues = []
    for i, (t, text) in enumerate(zip(times, texts)):
        text = clean(text)
        end = times[i + 1] if i + 1 < len(times) else t + 3
        if not text:
            continue
        if cues and cues[-1][2] == text and abs(cues[-1][1] - t) < 0.05:
            cues[-1] = (cues[-1][0], end, text)
        else:
            cues.append((t, end, text))
    return cues


def load(server, item_id, duration, progress=lambda fraction, label: None):
    """The movie's subtitle cues, or None if it has no English subtitles."""
    with tempfile.TemporaryDirectory() as tmp:
        dest = Path(tmp) / "subs"
        progress(0.0, "Fetching subtitles")
        kind = fetch(server, item_id, dest)
        if kind is None:
            return None
        return sup_cues(dest, duration, progress) if kind == "sup" else srt_cues(dest)
