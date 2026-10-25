"""
Finds where a film's credits are, by reading the text on screen.

The server hands over small still frames (one per keyframe) from the start and
end of the film. Apple's text recognition (the `ocr` program built from
ocr/ocr.swift) reads each one, and runs of frames that carry credit-like text
become "skip" regions. Gaps between runs are left alone, which is how a mid-
or post-credits scene stays out of the skipped stretch.
"""
import json
import subprocess
import tarfile
import tempfile
from pathlib import Path

import requests

HERE = Path(__file__).resolve().parent
OCR_BIN = HERE / "ocr" / "ocr"
OCR_BATCH = 250

# A frame carries "rolling credits" text when it has many lines of it, or
# "title" text when it has a name or two in clean type.
STRONG_LINES, STRONG_CHARS = 4, 25
TITLE_MIN_CHARS, TITLE_MIN_CONFIDENCE, TITLE_MIN_LETTER_SHARE = 6, 0.8, 0.75

STRONG_MERGE_GAP = 35.0     # rolling-credit frames this close belong to one run
TITLE_MERGE_GAP = 50.0      # stylized title sequences show names only now and then
BLACK_BRIDGE_GAP = 120.0    # a dark lull between two stretches of credits doesn't split them
BLACK_LUMA = 12
MIN_SPAN = 30.0             # a rolling-credits run shorter than this is a caption, not credits
MIN_FRAMES = 6
TITLE_MIN_SPAN, TITLE_MIN_FRAMES = 35.0, 5
# Title-only runs count only this close before rolling credits (or near the end).
TITLE_NEAR_ROLLING = 12 * 60.0
OPENING_MUST_START_BY = 10 * 60
# More than this share of a region's frames carrying text means subtitles or
# captions all the way through, not credits.
CAPTIONED_SHARE = 0.55


def fetch_frames(server, item_id, part, workdir):
    """Downloads and unpacks the frames. Returns (frames, duration) with frames = [(path, time, luma)]."""
    archive = Path(workdir) / f"{part}.tar"
    with requests.get(f"{server}/api/credits/{item_id}/frames", params={"part": part}, stream=True, timeout=(15, 900)) as r:
        r.raise_for_status()
        duration = float(r.headers.get("X-Duration", 0))
        with open(archive, "wb") as f:
            for chunk in r.iter_content(1 << 20):
                f.write(chunk)
    folder = Path(workdir) / part
    folder.mkdir(exist_ok=True)
    with tarfile.open(archive) as tar:
        tar.extractall(folder)
    archive.unlink()

    frames = []
    for line in (folder / "times.txt").read_text().splitlines():
        name, time, luma = line.split()
        frames.append((folder / name, float(time), int(luma)))
    return frames, duration


def classify(items):
    """(is_rolling, is_title) for the text lines found on one frame."""
    solid = [i for i in items if i["c"] >= 0.5 and sum(c.isalnum() for c in i["t"]) >= 3]
    chars = sum(sum(c.isalnum() for c in i["t"]) for i in solid)
    rolling = len(solid) >= STRONG_LINES and chars >= STRONG_CHARS

    title = False
    for i in items:
        alnum = [c for c in i["t"] if c.isalnum()]
        if (len(alnum) >= TITLE_MIN_CHARS and i["c"] >= TITLE_MIN_CONFIDENCE
                and sum(c.isalpha() for c in alnum) / len(alnum) >= TITLE_MIN_LETTER_SHARE):
            title = True
            break
    return rolling, rolling or title


def _ocr(paths, timeout):
    """Runs the text reader on some frames; None if it hangs or fails."""
    try:
        out = subprocess.run([str(OCR_BIN), *(str(p) for p in paths)], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None
    found = {}
    for line in out.stdout.splitlines():
        try:
            d = json.loads(line)
        except ValueError:
            continue
        found[d["file"]] = classify(d.get("items", []))
    return found


def read_frames(frames):
    """[(time, rolling, text_like, luma)] for each frame, by reading its text."""
    found = {}
    for i in range(0, len(frames), OCR_BATCH):
        batch = frames[i:i + OCR_BATCH]
        result = _ocr([p for p, _, _ in batch], timeout=120)
        if result is None:
            # The reader hung on something in this batch (it has, once). Go
            # frame by frame, giving up on any single frame after a few seconds.
            result = {}
            for path, _, _ in batch:
                one = _ocr([path], timeout=15)
                if one:
                    result.update(one)
        found.update(result)
    return sorted((t, *found.get(str(p), (False, False)), luma) for p, t, luma in frames)


def _runs(read, wanted, merge_gap):
    """Groups of frames (indices) satisfying `wanted`, joined across gaps up to `merge_gap`
    (or across a dark lull up to BLACK_BRIDGE_GAP)."""
    runs, current = [], None
    for index, frame in enumerate(read):
        if not wanted(frame):
            continue
        t = frame[0]
        if current:
            gap = t - read[current[-1]][0]
            between = read[current[-1] + 1:index]
            dark_lull = gap <= BLACK_BRIDGE_GAP and between and all(f[3] <= BLACK_LUMA for f in between)
            if gap <= merge_gap or dark_lull:
                current.append(index)
                continue
            runs.append(current)
        current = [index]
    if current:
        runs.append(current)
    return runs


def find_runs(read, region_end, near_end_from=None):
    """
    [(start, end, confidence)] for stretches of credits. `end` is the time of
    the first ordinary frame after the run (so a button can jump straight to the
    scene that follows), or `region_end` if the run reaches it.
    """
    chosen = []                                            # (first_index, last_index, frames)

    rolling = [r for r in _runs(read, lambda f: f[1], STRONG_MERGE_GAP)
               if read[r[-1]][0] - read[r[0]][0] >= MIN_SPAN and len(r) >= MIN_FRAMES]
    for r in rolling:
        chosen.append((r[0], r[-1], len(r)))

    first_rolling = min((read[r[0]][0] for r in rolling), default=None)
    # Frames with only a name or two on them; the dense rolling frames are handled above.
    for r in _runs(read, lambda f: f[2] and not f[1], TITLE_MERGE_GAP):
        start_t, end_t = read[r[0]][0], read[r[-1]][0]
        if end_t - start_t < TITLE_MIN_SPAN or len(r) < TITLE_MIN_FRAMES:
            continue
        near_rolling = first_rolling is not None and first_rolling - TITLE_NEAR_ROLLING <= start_t <= first_rolling
        near_end = near_end_from is not None and start_t >= near_end_from
        overlaps_rolling = any(c[0] <= r[-1] and r[0] <= c[1] for c in chosen)
        if (near_rolling or near_end) and not overlaps_rolling:
            chosen.append((r[0], r[-1], len(r)))

    # Two stretches with almost nothing between them (titles running straight
    # into rolling credits) are one place to skip.
    merged = []
    for first, last, frames in sorted(chosen):
        if merged and read[first][0] - read[merged[-1][1]][0] <= 30.0:
            merged[-1] = (merged[-1][0], max(merged[-1][1], last), merged[-1][2] + frames)
        else:
            merged.append((first, last, frames))

    found = []
    for first, last, frames in merged:
        after = last + 1
        end = min(read[after][0], read[last][0] + 15.0) if after < len(read) else region_end
        covered = last - first + 1
        found.append((read[first][0], end, round(frames / max(1, covered), 2)))
    return found


CACHE_DIR = HERE / "credit-cache"


def save_analysis(item_id, part, read, duration):
    """Keeps what was read from the frames, so the rules can be re-tuned without fetching them again."""
    CACHE_DIR.mkdir(exist_ok=True)
    (CACHE_DIR / f"{item_id}-{part}.json").write_text(json.dumps({"duration": duration, "read": read}))


def offers_from_reads(end_read, duration, start_read):
    """The skip offers for a film from what was read off its frames: [{kind, start, end, confidence, note}]."""
    offers = []
    for start, end, confidence in find_runs(end_read, duration, near_end_from=duration * 0.85):
        # A run that reaches the very end skips to the end of the film.
        offers.append({"kind": "credits", "start": start, "end": min(end, duration), "confidence": confidence,
                       "note": "end credits"})

    text_share = sum(1 for f in start_read if f[2]) / max(1, len(start_read))
    if start_read and text_share <= CAPTIONED_SHARE:
        for start, end, confidence in find_runs(start_read, start_read[-1][0]):
            if start <= OPENING_MUST_START_BY:
                offers.append({"kind": "intro", "start": start, "end": end, "confidence": confidence,
                               "note": "opening credits"})
    return offers


def analyse(server, item_id, report=lambda percent, label: None):
    """Fetches and reads a film's frames; returns its skip offers."""
    with tempfile.TemporaryDirectory() as tmp:
        report(5, "Fetching the ending")
        frames, duration = fetch_frames(server, item_id, "end", tmp)
        report(25, "Reading the ending")
        end_read = read_frames(frames)
        save_analysis(item_id, "end", end_read, duration)

        report(55, "Fetching the opening")
        frames, _ = fetch_frames(server, item_id, "start", tmp)
        report(75, "Reading the opening")
        start_read = read_frames(frames)
        save_analysis(item_id, "start", start_read, duration)
    return offers_from_reads(end_read, duration, start_read)


def reanalyse(item_id):
    """Re-applies the current rules to a film's saved reads, without fetching anything."""
    end = json.loads((CACHE_DIR / f"{item_id}-end.json").read_text())
    start = json.loads((CACHE_DIR / f"{item_id}-start.json").read_text())
    return offers_from_reads([tuple(f) for f in end["read"]], end["duration"], [tuple(f) for f in start["read"]])
