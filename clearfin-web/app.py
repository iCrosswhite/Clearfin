import collections
import datetime
import hashlib
import json
import os
import queue
import re
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import uuid
from pathlib import Path

import requests
from flask import Flask, Response, jsonify, render_template, request, send_file

import home_videos

app = Flask(__name__)

JELLYFIN_URL = os.environ.get("JELLYFIN_URL", "http://10.0.4.71:8096").rstrip("/")
JELLYFIN_API_KEY = os.environ.get("JELLYFIN_API_KEY", "")

DB_PATH = Path("/data/segments.db")
# Filtered files (and the ffmpeg temp working files while building them) live
# on the same external SSD as the source media, not the Docker volume (which
# sits on the Pi's SD card). This is both much faster to write to and means
# the filtered copy persists permanently alongside the original — it'll
# still be there years from now, same as any other file on that drive.
FILTERED_DIR = Path("/filtered")

# Jellyfin reports library paths as it sees them inside its own container
# (e.g. /data/Movies/...). We mount the same host media folder read-only at
# /media, so translate the prefix to find the real file.
JELLYFIN_PATH_PREFIX = "/data"
LOCAL_MEDIA_PREFIX = "/media"

# Safety padding (seconds) applied when cutting, so a keyframe-snapped trim
# never leaves a sliver of skipped content visible.
CUT_PAD_SECONDS = 1.0

# Safety padding (seconds) applied to each end of a mute window.
#
# Two reasons this is needed:
#  1. ffmpeg evaluates `volume=enable=...` per audio frame (~23ms), so the
#     frame straddling the start boundary plays through unmuted — measured
#     at -12dB against -91dB for the rest of the window. That leak is the
#     leading consonant of the word, i.e. the part that makes it
#     recognisable, so trimming it matters more than the duration suggests.
#  2. Marking by hand is only accurate to a couple of tenths.
#
# The asymmetry is deliberate: erring early costs a moment of silence
# nobody notices, while erring late defeats the entire feature.
MUTE_PAD_SECONDS = 0.25

# One ffmpeg build per output file at a time. Without this, concurrent
# /api/prepare requests for the same item (e.g. a retry, or multiple
# clients) each spawn their own ffmpeg pipeline and fight over the Pi's
# CPU/disk, which can turn a several-second remux into tens of minutes.
_build_locks_guard = threading.Lock()
_build_locks: dict[str, threading.Lock] = {}


def _lock_for(key):
    with _build_locks_guard:
        lock = _build_locks.setdefault(key, threading.Lock())
    return lock


# ── Database ──────────────────────────────────────────────────────────────────

def get_db():
    conn = sqlite3.connect(str(DB_PATH))
    conn.row_factory = sqlite3.Row
    return conn


def init_db():
    DB_PATH.parent.mkdir(parents=True, exist_ok=True)
    FILTERED_DIR.mkdir(parents=True, exist_ok=True)
    with get_db() as conn:
        conn.execute("""
            CREATE TABLE IF NOT EXISTS segments (
                id         TEXT PRIMARY KEY,
                item_id    TEXT NOT NULL,
                type       TEXT NOT NULL,
                start_ticks INTEGER NOT NULL,
                end_ticks   INTEGER NOT NULL
            )
        """)
        # DECISION (2026-10): segments found by the automatic profanity scan
        # live in the same table as hand-made ones (so the filtered-copy build
        # and the cache key treat them identically), tagged `source = 'auto'`
        # so a re-scan can replace its own results without touching anything
        # edited by hand.
        cols = {r["name"] for r in conn.execute("PRAGMA table_info(segments)")}
        if "source" not in cols:
            conn.execute("ALTER TABLE segments ADD COLUMN source TEXT NOT NULL DEFAULT 'manual'")
        if "note" not in cols:
            conn.execute("ALTER TABLE segments ADD COLUMN note TEXT")
        # `enabled = 0` means "found, but left in" — the user switched it off.
        # Such segments are kept (so the choice survives) but ignored by the
        # filtered-copy build, the cache key and the apps.
        if "enabled" not in cols:
            conn.execute("ALTER TABLE segments ADD COLUMN enabled INTEGER NOT NULL DEFAULT 1")
        if "quote" not in cols:
            conn.execute("ALTER TABLE segments ADD COLUMN quote TEXT")
        if "category" not in cols:
            conn.execute("ALTER TABLE segments ADD COLUMN category TEXT")
        # 0 = the scan heard this word once but not on a second listen, so it
        # may not actually be spoken (see verify() in the Mac worker).
        if "verified" not in cols:
            conn.execute("ALTER TABLE segments ADD COLUMN verified INTEGER NOT NULL DEFAULT 1")
        if "confidence" not in cols:
            conn.execute("ALTER TABLE segments ADD COLUMN confidence REAL")
        # Where a scan find was corroborated: NULL = heard in the audio only (no
        # subtitles to compare), 'both' = heard and in the subtitles, 'subtitles'
        # = in the subtitles but not clearly heard, 'audio' = heard but the
        # subtitles at that moment don't contain it.
        if "evidence" not in cols:
            conn.execute("ALTER TABLE segments ADD COLUMN evidence TEXT")

        # When each filtered copy was last built, played or downloaded; drives
        # the automatic cleanup (see run_cleanup).
        conn.execute("""
            CREATE TABLE IF NOT EXISTS filtered_use (
                filename  TEXT PRIMARY KEY,
                last_used REAL NOT NULL
            )
        """)
        conn.execute("""
            CREATE TABLE IF NOT EXISTS process_jobs (
                item_id    TEXT PRIMARY KEY,
                name       TEXT,
                status     TEXT NOT NULL,
                percent    INTEGER NOT NULL DEFAULT 0,
                label      TEXT,
                error      TEXT,
                found      INTEGER,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            )
        """)
        # Which version each device is playing ("filtered" or "original"), reported
        # by the app when a movie starts, so the parent's screen can follow the
        # file that is really playing.
        conn.execute("""
            CREATE TABLE IF NOT EXISTS play_modes (
                device_id  TEXT NOT NULL,
                item_id    TEXT NOT NULL,
                mode       TEXT NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY (device_id, item_id)
            )
        """)
        # Devices a parent has locked out. device_id '*' means every device.
        conn.execute("""
            CREATE TABLE IF NOT EXISTS device_locks (
                device_id  TEXT PRIMARY KEY,
                locked     INTEGER NOT NULL DEFAULT 1,
                message    TEXT,
                updated_at REAL NOT NULL
            )
        """)
        # Names for the Apple TVs. They all call themselves "AppleTV" to Jellyfin,
        # so a notification can't say which room unless somebody tells us.
        conn.execute("""
            CREATE TABLE IF NOT EXISTS device_names (
                device_id TEXT PRIMARY KEY,
                name      TEXT NOT NULL
            )
        """)
        # Times playback froze mid-movie (the spinner), reported by the apps, so
        # patchy Wi-Fi or a slow file can be told apart later.
        conn.execute("""
            CREATE TABLE IF NOT EXISTS stall_log (
                id        INTEGER PRIMARY KEY AUTOINCREMENT,
                device_id TEXT NOT NULL,
                item_id   TEXT NOT NULL,
                at        REAL NOT NULL,
                position  REAL,
                seconds   REAL,
                ahead     REAL,
                mode      TEXT
            )
        """)
        # Spots flagged from the phone while watching, to come back to and edit.
        conn.execute("""
            CREATE TABLE IF NOT EXISTS flags (
                id          INTEGER PRIMARY KEY AUTOINCREMENT,
                item_id     TEXT NOT NULL,
                position    REAL NOT NULL,
                device_id   TEXT,
                created_at  REAL NOT NULL,
                note        TEXT,
                resolved_at REAL
            )
        """)
        # Added later: the player's audio state, for skip-backs (sound checks).
        if "detail" not in {r[1] for r in conn.execute("PRAGMA table_info(stall_log)")}:
            conn.execute("ALTER TABLE stall_log ADD COLUMN detail TEXT")
        # "Skip intro" / "Skip credits" buttons offered during playback. Kept apart
        # from `segments` on purpose: those are cut or muted automatically by
        # the filtered copy and by every app, while these are only offered.
        conn.execute("""
            CREATE TABLE IF NOT EXISTS skip_offers (
                id          TEXT PRIMARY KEY,
                item_id     TEXT NOT NULL,
                kind        TEXT NOT NULL,
                start_ticks INTEGER NOT NULL,
                end_ticks   INTEGER NOT NULL,
                source      TEXT NOT NULL DEFAULT 'auto',
                enabled     INTEGER NOT NULL DEFAULT 1,
                confidence  REAL,
                note        TEXT
            )
        """)
        conn.execute("""
            CREATE TABLE IF NOT EXISTS credit_jobs (
                item_id    TEXT PRIMARY KEY,
                name       TEXT,
                status     TEXT NOT NULL,
                percent    INTEGER NOT NULL DEFAULT 0,
                label      TEXT,
                error      TEXT,
                found      INTEGER,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            )
        """)
        # iPhones that get "an Apple TV started watching" notifications.
        conn.execute("""
            CREATE TABLE IF NOT EXISTS push_devices (
                token      TEXT PRIMARY KEY,
                env        TEXT NOT NULL DEFAULT 'sandbox',
                created_at REAL NOT NULL,
                last_seen  REAL NOT NULL
            )
        """)
        # Order in the scan queue (lower runs first); NULL means "by created_at".
        pcols = {r["name"] for r in conn.execute("PRAGMA table_info(process_jobs)")}
        if "priority" not in pcols:
            conn.execute("ALTER TABLE process_jobs ADD COLUMN priority REAL")

        # Deleted segments are kept for a while so a slip can be undone (see
        # delete_segment). The whole row is stored, so a restore brings back the
        # quote, the on/off switch and everything else exactly as it was.
        conn.execute("""
            CREATE TABLE IF NOT EXISTS segment_trash (
                trash_id   TEXT PRIMARY KEY,
                item_id    TEXT NOT NULL,
                row_json   TEXT NOT NULL,
                deleted_at REAL NOT NULL
            )
        """)
        # The "listen to the finished copy" check (see the audit routes).
        conn.execute("""
            CREATE TABLE IF NOT EXISTS audit_jobs (
                item_id    TEXT PRIMARY KEY,
                copy_name  TEXT NOT NULL,
                status     TEXT NOT NULL,
                percent    INTEGER NOT NULL DEFAULT 0,
                label      TEXT,
                error      TEXT,
                result     TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL
            )
        """)
        acols = {r["name"] for r in conn.execute("PRAGMA table_info(audit_jobs)")}
        if "name" not in acols:
            conn.execute("ALTER TABLE audit_jobs ADD COLUMN name TEXT")
        conn.commit()


with app.app_context():
    init_db()

home_videos_page = home_videos.create_blueprint(JELLYFIN_URL, JELLYFIN_API_KEY, get_db)
app.register_blueprint(home_videos_page)


# ── Helpers ───────────────────────────────────────────────────────────────────

def jf_auth(token):
    """
    Jellyfin's current way to present an access token or API key.

    DECISION (2026-11): Jellyfin 12 stops reading the older X-Emby-Token header
    ("legacy authorization" is switched off by default there, including on
    upgraded servers). The Authorization header below works on 10.11 as well
    (checked against this server), so using it now means the upgrade can't
    cut Clearfin off from Jellyfin.
    """
    return {"Authorization": f'MediaBrowser Token="{token}"'}


def jf_headers():
    return {
        **jf_auth(JELLYFIN_API_KEY),
        "Content-Type": "application/json",
    }


# ── ClearFin filtering ───────────────────────────────────────────────────────

def get_item_segments(item_id):
    with get_db() as conn:
        rows = conn.execute(
            "SELECT type, start_ticks, end_ticks FROM segments "
            "WHERE item_id = ? AND enabled = 1 ORDER BY start_ticks",
            (item_id,),
        ).fetchall()
    return [
        {"type": r["type"], "start": r["start_ticks"] / 10_000_000, "end": r["end_ticks"] / 10_000_000}
        for r in rows
    ]


def jellyfin_item_info(item_id):
    r = requests.get(
        f"{JELLYFIN_URL}/Items",
        headers=jf_headers(),
        params={"ids": item_id, "Fields": "Path", "Recursive": "true"},
        timeout=10,
    )
    r.raise_for_status()
    results = r.json().get("Items", [])
    if not results:
        raise RuntimeError(f"Jellyfin returned no item for id {item_id}")
    data = results[0]
    jf_path = data.get("Path")
    duration = data.get("RunTimeTicks", 0) / 10_000_000

    print(f"[ClearFin] item {item_id}: Jellyfin reports Path={jf_path!r}", flush=True)

    if not jf_path:
        raise RuntimeError(f"Jellyfin returned no Path for item {item_id} (is Fields=Path supported?)")

    if jf_path.startswith(JELLYFIN_PATH_PREFIX):
        local_path = LOCAL_MEDIA_PREFIX + jf_path[len(JELLYFIN_PATH_PREFIX):]
    else:
        # Path didn't start with the expected /data prefix — log so we can see
        # what Jellyfin is actually reporting and fix JELLYFIN_PATH_PREFIX.
        print(
            f"[ClearFin] WARNING: path {jf_path!r} does not start with "
            f"expected prefix {JELLYFIN_PATH_PREFIX!r} — using as-is, this will "
            f"likely fail to resolve inside the container.",
            flush=True,
        )
        local_path = jf_path

    print(f"[ClearFin] item {item_id}: resolved local_path={local_path!r} exists={os.path.exists(local_path)}", flush=True)

    return local_path, duration


# Bump when the way filtered files are built changes in a way that makes old
# cached files wrong. It's part of the cache key, so every movie built the old
# way is rebuilt the next time it's requested instead of being served forever.
#   2 (2026-10): audio re-encode with TNS off — see _build_filtered_file_locked.
FILTER_BUILD_VERSION = 2


def segments_cache_key(segments):
    raw = f"v{FILTER_BUILD_VERSION}|" + "|".join(f"{s['type']}:{s['start']}:{s['end']}" for s in segments)
    return hashlib.sha1(raw.encode()).hexdigest()[:16]


def run_ffmpeg(args, label="", duration=None, on_progress=None, timeout=3600):
    """
    Runs ffmpeg non-interactively. Without -nostdin and a disconnected stdin,
    ffmpeg can block forever waiting for keyboard input when run from a
    script/container with no real TTY attached — this is what caused prepare
    requests to hang indefinitely. A timeout is also set as a hard backstop.

    If `duration` (seconds of output expected) and `on_progress` are given,
    `on_progress(fraction)` is called as ffmpeg reports how much it has
    written, so slow stages can show real progress instead of sitting still.

    CORRECTION (2026-10): the backstop was 600s, which killed the audio-mute
    pass on a full-length movie (it re-encodes the whole soundtrack and takes
    longer than that on the Pi), failing the entire build.
    """
    started = time.monotonic()

    with tempfile.TemporaryFile() as err:
        proc = subprocess.Popen(
            ["ffmpeg", "-y", "-nostdin", "-progress", "pipe:1", "-nostats", *args],
            stdout=subprocess.PIPE,
            stderr=err,
            stdin=subprocess.DEVNULL,
            text=True,
        )

        try:
            for line in proc.stdout:
                if time.monotonic() - started > timeout:
                    proc.kill()
                    raise subprocess.TimeoutExpired(args, timeout)

                if on_progress and duration and line.startswith("out_time_us="):
                    try:
                        microseconds = int(line.split("=", 1)[1])
                    except ValueError:
                        continue
                    if microseconds >= 0:
                        on_progress(min(1.0, microseconds / 1_000_000 / duration))

            proc.wait()
        finally:
            if proc.poll() is None:
                proc.kill()

        if proc.returncode != 0:
            err.seek(0)
            raise subprocess.CalledProcessError(
                proc.returncode, args, stderr=err.read()
            )

    elapsed = time.monotonic() - started
    print(f"[ClearFin] ffmpeg stage '{label}' took {elapsed:.1f}s", flush=True)


# ── Browser preview (remux) ──────────────────────────────────────────────────
#
# The library is H.264 + AAC inside MKV. Browsers handle those codecs fine but
# refuse the MKV container, so the review player got a black frame. The fix is
# a container swap only — `-c copy`, no re-encode, no quality loss, and fast
# enough to be practical on a Pi (it's bounded by disk I/O, not CPU).
#
# Previews live beside the filtered copies on the external SSD so they survive
# restarts and don't fill the SD card.

PREVIEW_DIR = FILTERED_DIR / "previews"

# Codecs a browser can play once they're in an MP4 container.
BROWSER_VIDEO_CODECS = {"h264"}
BROWSER_AUDIO_CODECS = {"aac", "mp3"}
BROWSER_CONTAINERS = {".mp4", ".m4v"}

# item_id -> "building" | "ready" | "error: <reason>"
_preview_state: dict[str, str] = {}
_preview_state_guard = threading.Lock()


def _set_preview_state(item_id, state):
    with _preview_state_guard:
        _preview_state[item_id] = state


def get_preview_state(item_id):
    with _preview_state_guard:
        return _preview_state.get(item_id)


def preview_path(item_id):
    return PREVIEW_DIR / f"{item_id}-preview.mp4"


def probe_codecs(path):
    """Returns (video_codec, audio_codec), either possibly None."""
    def probe(stream):
        result = subprocess.run(
            [
                "ffprobe", "-v", "error",
                "-select_streams", stream,
                "-show_entries", "stream=codec_name",
                "-of", "default=noprint_wrappers=1:nokey=1",
                str(path),
            ],
            capture_output=True, text=True, timeout=60,
        )
        return (result.stdout or "").strip().split("\n")[0] or None

    return probe("v:0"), probe("a:0")


def is_browser_playable(path):
    """True when the file can be served to a browser as-is, no remux needed."""
    if Path(path).suffix.lower() not in BROWSER_CONTAINERS:
        return False

    video, audio = probe_codecs(path)
    return video in BROWSER_VIDEO_CODECS and audio in BROWSER_AUDIO_CODECS


def build_preview_file(item_id, local_path):
    """
    Remuxes the source into a browser-playable MP4. Stream copy only.

    Only the first video and audio track are carried over: MKV subtitle
    tracks are often PGS/SSA, which MP4 cannot hold, and including them
    makes ffmpeg fail outright. Subtitles aren't needed to mark timecodes.

    `+faststart` moves the index to the front of the file so the browser can
    start playing and seek immediately instead of downloading the whole thing
    first — without it, scrubbing is unusable, which defeats the purpose.
    """
    out_path = preview_path(item_id)

    lock = _lock_for(str(out_path))
    with lock:
        if out_path.exists():
            _set_preview_state(item_id, "ready")
            return out_path

        PREVIEW_DIR.mkdir(parents=True, exist_ok=True)

        started = time.monotonic()
        print(f"[ClearFin] building browser preview for {item_id}", flush=True)

        # Write to a temp name first so an interrupted build can never leave a
        # truncated file that later looks like a valid cached preview.
        tmp_path = out_path.with_suffix(".partial.mp4")

        try:
            run_ffmpeg(
                [
                    "-i", str(local_path),
                    "-map", "0:v:0", "-map", "0:a:0",
                    "-c", "copy",
                    "-sn", "-dn",
                    "-movflags", "+faststart",
                    str(tmp_path),
                ],
                label=f"preview remux {item_id}",
            )
            tmp_path.replace(out_path)
        except Exception:
            tmp_path.unlink(missing_ok=True)
            raise

        elapsed = time.monotonic() - started
        print(f"[ClearFin] preview for {item_id} built in {elapsed:.1f}s", flush=True)

        _set_preview_state(item_id, "ready")
        return out_path


# ── Filtered build progress ──────────────────────────────────────────────────
#
# Building a filtered copy takes long enough that a client sitting on the
# blocking /api/prepare call looks frozen. Each ffmpeg stage reports in here so
# the Apple TV can show a real progress bar instead of a silent stall.
#
# Progress is stage-based rather than derived from ffmpeg's own output: the
# pipeline is a known number of discrete steps (one trim per kept range, a
# concat, and optionally an audio mute pass), which is both simpler and more
# honest than trying to interpolate within a stream copy that finishes in
# bursts.

_build_progress: dict[str, dict] = {}
_build_progress_guard = threading.Lock()


def _set_build_progress(item_id, percent, label):
    with _build_progress_guard:
        _build_progress[item_id] = {
            "percent": max(0, min(100, int(percent))),
            "label": label,
        }


def _clear_build_progress(item_id):
    with _build_progress_guard:
        _build_progress.pop(item_id, None)


def get_build_progress(item_id):
    with _build_progress_guard:
        return _build_progress.get(item_id)


def build_filtered_file(item_id, local_path, duration, segments):
    key = segments_cache_key(segments)
    out_path = FILTERED_DIR / f"{item_id}-{key}.mp4"

    # Serialize builds of this exact output so concurrent/retry requests for
    # the same item don't spawn duplicate ffmpeg pipelines that fight each
    # other for the Pi's CPU and disk.
    lock = _lock_for(str(out_path))
    with lock:
        if out_path.exists():
            _clear_build_progress(item_id)
            return out_path

        try:
            return _build_filtered_file_locked(item_id, local_path, duration, segments, out_path)
        finally:
            _clear_build_progress(item_id)


def _build_filtered_file_locked(item_id, local_path, duration, segments, out_path):
    skips = [s for s in segments if s["type"] != "Commercial"]
    mutes = [s for s in segments if s["type"] == "Commercial"]

    # Merge/clamp skip ranges with safety padding, keep them sorted & non-overlapping.
    ranges = []
    for s in sorted(skips, key=lambda s: s["start"]):
        start = max(0.0, s["start"] - CUT_PAD_SECONDS)
        end = min(duration, s["end"] + CUT_PAD_SECONDS)
        if ranges and start <= ranges[-1][1]:
            ranges[-1] = (ranges[-1][0], max(ranges[-1][1], end))
        else:
            ranges.append((start, end))

    # Check there is room before spending twelve minutes finding out there isn't.
    # The most space a build needs at once is about twice the movie (the muted
    # copy plus the trimmed parts, or the parts plus the joined file); with only
    # mutes, no cutting, it is the movie once. Without this a full drive showed
    # up as "ffmpeg returned exit status 228".
    try:
        source_bytes = os.path.getsize(local_path)
    except OSError:
        source_bytes = 0
    free_bytes = shutil.disk_usage(FILTERED_DIR).free
    factor = 1.15 if (mutes and not ranges) else 2.15
    needed_bytes = int(source_bytes * factor) + (1 << 30)
    if source_bytes and free_bytes < needed_bytes:
        raise RuntimeError(
            f"Not enough disk space to build this copy: it needs about {needed_bytes / 1e9:.0f} GB free "
            f"and only {free_bytes / 1e9:.0f} GB is. Press \u201cDone reviewing\u201d on movies you've finished "
            f"(each review file is 5\u201313 GB), or free up space on the media drive."
        )

    build_started = time.monotonic()
    print(f"[ClearFin] starting build for {item_id} -> {out_path.name}", flush=True)

    with tempfile.TemporaryDirectory(dir=str(FILTERED_DIR)) as tmp:
        tmp = Path(tmp)
        part_paths = []

        keep_ranges = []
        cursor = 0.0
        for start, end in ranges:
            if start > cursor:
                keep_ranges.append((cursor, start))
            cursor = end
        if cursor < duration:
            keep_ranges.append((cursor, duration))

        # Progress accounting. The audio-mute pass re-encodes the whole
        # soundtrack and dwarfs the stream-copy trims and the concat, so it
        # carries most of the weight; within a stage ffmpeg's own progress
        # fills in the fraction so the bar moves continuously.
        MUTE_WEIGHT = 20
        total_weight = (MUTE_WEIGHT if mutes else 0) + len(keep_ranges) + 1
        completed_weight = 0

        def report(label, stage_fraction=0.0, stage_weight=0):
            _set_build_progress(
                item_id,
                percent=((completed_weight + stage_fraction * stage_weight) / total_weight) * 100,
                label=label,
            )

        report("Preparing")

        # ── Mute FIRST, then cut ──
        #
        # DECISION (2026-08): mutes are applied to the untouched source
        # before any trimming, so their timestamps are plain original times
        # needing no translation.
        #
        # This replaces a to_composition() mapping that converted mute times
        # into post-cut time using the *requested* cut points. Stream-copy
        # trims can only cut on keyframes, so the real cuts land somewhere
        # else — measured at 1.9s off with a 2s keyframe interval. Every
        # skip shifted every later mute by that error, and since mute
        # windows are often well under a second, they missed the word
        # entirely. That produced both the constant offset and the
        # "sometimes it just doesn't bleep" behaviour.
        #
        # Muting before cutting costs a little more time (the audio pass now
        # covers the whole movie rather than the trimmed version) but is
        # exact, and exactness is the entire point of this feature.
        source_path = local_path

        if mutes:
            report("Muting audio")

            filters = []
            for m in sorted(mutes, key=lambda m: m["start"]):
                if m["end"] <= m["start"]:
                    continue

                a = max(0.0, m["start"] - MUTE_PAD_SECONDS)
                b = min(duration, m["end"] + MUTE_PAD_SECONDS)
                filters.append(f"volume=enable='between(t,{a},{b})':volume=0")

            muted_path = tmp / "muted.mp4"

            # Explicit stream mapping because this now reads the original
            # container: library files are MKV and often carry subtitle
            # tracks MP4 cannot hold, which would fail the mux outright.
            run_ffmpeg([
                "-i", str(local_path),
                "-map", "0:v:0", "-map", "0:a:0",
                "-c:v", "copy",
                "-af", ",".join(filters),
                "-c:a", "aac",
                # DECISION (2026-10): TNS (temporal noise shaping) off.
                # ffmpeg's built-in AAC encoder emits TNS frames that Apple's
                # decoder (iPhone, Apple TV, AirPlay — everything using
                # AVPlayer) quietly drops. Each dropped frame shifts all later
                # audio ~20ms earlier relative to the video, so a movie
                # slowly slipped out of sync, with an audible glitch at each
                # drop. Measured on Ant-Man: 293ms lost in the first 5.5
                # minutes with TNS on, exactly 0ms with it off (decoding the
                # same encoder output with ffmpeg showed no loss, which is why
                # this only ever showed on Apple devices). The other optional
                # encoder features (PNS, intensity stereo, M/S) were tested
                # individually and are not involved.
                "-aac_tns", "0",
                "-sn", "-dn",
                str(muted_path),
            ], label="mute audio mix", duration=duration,
                on_progress=lambda f: report("Muting audio", f, MUTE_WEIGHT))

            source_path = str(muted_path)
            completed_weight += MUTE_WEIGHT
            report("Muted audio")

            if not ranges:
                # Nothing to cut: the muted file is already the finished copy.
                # (Trimming and joining it would only make two more full copies.)
                os.replace(muted_path, out_path)
                _set_build_progress(item_id, percent=100, label="Finished")
                print(f"[ClearFin] build for {item_id} finished (mutes only) in {time.monotonic() - build_started:.1f}s", flush=True)
                return out_path

        for i, (a, b) in enumerate(keep_ranges):
            if b - a < 0.5:
                completed_weight += 1
                continue

            report(f"Trimming part {i + 1} of {len(keep_ranges)}")

            part = tmp / f"part_{i}.mp4"
            run_ffmpeg([
                "-ss", str(a), "-to", str(b),
                # Reads the muted intermediate when there are mutes, otherwise
                # the original source. Either way the audio is already final.
                "-i", source_path,
                "-c", "copy", "-avoid_negative_ts", "make_zero",
                str(part),
            ], label=f"trim part_{i} ({a:.1f}-{b:.1f})",
                duration=b - a,
                on_progress=lambda f, i=i: report(
                    f"Trimming part {i + 1} of {len(keep_ranges)}", f, 1
                ))
            part_paths.append(part)

            completed_weight += 1
            report(f"Trimmed part {i + 1} of {len(keep_ranges)}")

        if not part_paths:
            raise RuntimeError("no keep ranges produced")

        # The muted copy has been cut into parts; it is a full movie's worth of
        # disk that nothing needs any more.
        if source_path != local_path:
            try:
                os.unlink(source_path)
            except OSError:
                pass

        list_file = tmp / "list.txt"
        list_file.write_text("".join(f"file '{p}'\n" for p in part_paths))

        report("Joining scenes")

        cut_path = tmp / "cut.mp4"
        run_ffmpeg(
            ["-f", "concat", "-safe", "0", "-i", str(list_file), "-c", "copy", str(cut_path)],
            label="concat",
        )

        completed_weight += 1
        report("Joined scenes")

        # Likewise the parts: the joined file replaces them.
        for part in part_paths:
            try:
                os.unlink(part)
            except OSError:
                pass

        # Audio was already muted before the cuts, so the joined file is the
        # finished article — nothing left to do but publish it.
        #
        # Atomic hand-off: the cache path only ever gains a fully written
        # file. os.replace is atomic within a filesystem, and tmp lives
        # inside FILTERED_DIR precisely so this is a rename, not a copy.
        # Writing straight to out_path previously meant an interrupted build
        # (container restart, OOM kill) left a truncated MP4 exactly where a
        # finished one belongs — and since build_filtered_file trusts any
        # file that exists there, it was served forever and never rebuilt.
        os.replace(cut_path, out_path)

    _set_build_progress(item_id, percent=100, label="Finished")

    total = time.monotonic() - build_started
    print(f"[ClearFin] build for {item_id} finished in {total:.1f}s total", flush=True)
    return out_path


# ── Routes ────────────────────────────────────────────────────────────────────

@app.route("/")
def index():
    return render_template("index.html")


@app.route("/api/movies")
def movies():
    r = requests.get(
        f"{JELLYFIN_URL}/Items",
        headers=jf_headers(),
        params={
            "IncludeItemTypes": "Movie",
            "Recursive": "true",
            "SortBy": "SortName",
            "SortOrder": "Ascending",
            "Limit": "1000",
        },
        timeout=10,
    )
    return jsonify(r.json()), r.status_code


# TV browsing.
#
# Everything downstream of the library grid — segments, preview building,
# streaming, filtered builds — is keyed on a Jellyfin item ID and never asks
# what kind of item it is, so episodes needed no new machinery. The only
# reason they couldn't be edited was that /api/movies asks Jellyfin for
# IncludeItemTypes=Movie and nothing else ever fetched them.
#
# Episodes are reached through their series rather than listed flat: a flat
# list would be 155 rows today and unusable at any real library size, and
# season/episode numbers only make sense in the context of a show.
@app.route("/api/series")
def series():
    r = requests.get(
        f"{JELLYFIN_URL}/Items",
        headers=jf_headers(),
        params={
            "IncludeItemTypes": "Series",
            "Recursive": "true",
            "SortBy": "SortName",
            "SortOrder": "Ascending",
            "Limit": "1000",
        },
        timeout=10,
    )
    return jsonify(r.json()), r.status_code


@app.route("/api/episodes/<series_id>")
def episodes(series_id):
    r = requests.get(
        f"{JELLYFIN_URL}/Items",
        headers=jf_headers(),
        params={
            "ParentId": series_id,
            "IncludeItemTypes": "Episode",
            "Recursive": "true",
            # Sort by season then episode so the client can group by
            # ParentIndexNumber without sorting again.
            "SortBy": "ParentIndexNumber,IndexNumber",
            "SortOrder": "Ascending",
            "Limit": "2000",
        },
        timeout=10,
    )
    return jsonify(r.json()), r.status_code


@app.route("/api/image/<item_id>")
def image(item_id):
    r = requests.get(
        f"{JELLYFIN_URL}/Items/{item_id}/Images/Primary",
        headers=jf_auth(JELLYFIN_API_KEY),
        params={"maxHeight": 300, "maxWidth": 200, "quality": 90},
        timeout=10,
    )
    content_type = r.headers.get("Content-Type", "image/jpeg")
    return Response(r.content, content_type=content_type)


@app.route("/api/backdrop/<item_id>")
def backdrop(item_id):
    """The wide banner picture for a movie's page; falls back to the poster."""
    for kind in ("Backdrop", "Thumb", "Primary"):
        try:
            r = requests.get(
                f"{JELLYFIN_URL}/Items/{item_id}/Images/{kind}",
                headers=jf_auth(JELLYFIN_API_KEY),
                params={"maxWidth": 1400, "quality": 80},
                timeout=10,
            )
        except Exception:
            continue
        if r.status_code == 200:
            resp = Response(r.content, content_type=r.headers.get("Content-Type", "image/jpeg"))
            resp.headers["Cache-Control"] = "public, max-age=86400"
            return resp
    return Response(status=404)


@app.route("/api/segments/<item_id>", methods=["GET"])
def get_segments(item_id):
    # The iPhone/Apple TV apps call this without `all` and must never see a
    # switched-off segment, or they would enforce it live.
    include_all = request.args.get("all") == "1"
    with get_db() as conn:
        rows = conn.execute(
            "SELECT id, item_id, type, start_ticks, end_ticks, source, note, enabled, quote, category, verified, confidence, evidence "
            "FROM segments WHERE item_id = ? "
            + ("" if include_all else "AND enabled = 1 ")
            + "ORDER BY start_ticks",
            (item_id,),
        ).fetchall()
    items = [
        {
            "Id": row["id"],
            "ItemId": row["item_id"],
            "Type": row["type"],
            "StartTicks": row["start_ticks"],
            "EndTicks": row["end_ticks"],
            "Source": row["source"],
            "Note": row["note"],
            "Enabled": bool(row["enabled"]),
            "Quote": row["quote"],
            "Category": row["category"],
            "Verified": bool(row["verified"]),
            "Confidence": row["confidence"],
            "Evidence": row["evidence"],
        }
        for row in rows
    ]
    return jsonify({"Items": items})


# ── Automatic profanity scan ──────────────────────────────────────────────────
#
# The scan itself (speech-to-text) is far too heavy for the Pi, so it runs on
# the Mac. This side is only a queue: the page queues a movie, a worker on the
# Mac polls for it, pulls the movie's audio from here, and posts the detected
# words back. Nothing connects *to* the Mac, so it can sleep, move networks,
# or be off entirely — queued movies just wait.

_worker_last_seen = 0.0
STALE_RUNNING_SECONDS = 600


def _job_json(row):
    if row is None:
        return {"status": "none"}
    return {
        "status": row["status"],
        "percent": row["percent"],
        "label": row["label"],
        "error": row["error"],
        "found": row["found"],
    }


def worker_online():
    """
    The Mac asks for work every few seconds while idle, but not while it is
    busy with a scan, so "heard from it lately" alone said "offline" mid-scan.
    A job that reported progress in the last two minutes counts as proof too.
    """
    now = time.time()
    if now - _worker_last_seen < 30:
        return True
    with get_db() as conn:
        busy = conn.execute(
            "SELECT 1 FROM process_jobs WHERE status = 'running' AND updated_at > ? "
            "UNION SELECT 1 FROM audit_jobs WHERE status = 'running' AND updated_at > ? "
            "UNION SELECT 1 FROM credit_jobs WHERE status = 'running' AND updated_at > ? LIMIT 1",
            (now - 120, now - 120, now - 120),
        ).fetchone()
    return busy is not None


@app.route("/api/process/worker", methods=["GET"])
def process_worker_status():
    return jsonify({"online": worker_online()})


@app.route("/api/process/next", methods=["GET"])
def process_next():
    """Called by the Mac worker. Claims the oldest queued movie, if any."""
    global _worker_last_seen
    _worker_last_seen = time.time()

    now = time.time()
    with get_db() as conn:
        # A worker that died mid-scan leaves its job "running" forever;
        # put it back in the queue.
        conn.execute(
            "UPDATE process_jobs SET status = 'queued', label = 'Waiting', updated_at = ? "
            "WHERE status = 'running' AND updated_at < ?",
            (now, now - STALE_RUNNING_SECONDS),
        )
        row = conn.execute(
            "SELECT item_id, name FROM process_jobs WHERE status = 'queued' "
            "ORDER BY COALESCE(priority, created_at), created_at LIMIT 1"
        ).fetchone()
        if row is None:
            conn.commit()
            return "", 204
        conn.execute(
            "UPDATE process_jobs SET status = 'running', percent = 0, label = 'Starting', "
            "error = NULL, updated_at = ? WHERE item_id = ?",
            (now, row["item_id"]),
        )
        conn.commit()
    return jsonify({"item_id": row["item_id"], "name": row["name"]})


@app.route("/api/process/<item_id>", methods=["GET"])
def process_status(item_id):
    with get_db() as conn:
        row = conn.execute("SELECT * FROM process_jobs WHERE item_id = ?", (item_id,)).fetchone()
    return jsonify(_job_json(row))


@app.route("/api/process/<item_id>", methods=["POST"])
def process_queue(item_id):
    body = request.json or {}
    now = time.time()
    with get_db() as conn:
        row = conn.execute("SELECT status FROM process_jobs WHERE item_id = ?", (item_id,)).fetchone()
        if row is not None and row["status"] in ("queued", "running"):
            return jsonify({"status": row["status"]})
        conn.execute(
            "INSERT INTO process_jobs (item_id, name, status, percent, label, error, found, created_at, updated_at, priority) "
            "VALUES (?, ?, 'queued', 0, 'Waiting for your Mac', NULL, NULL, ?, ?, ?) "
            "ON CONFLICT(item_id) DO UPDATE SET name = excluded.name, status = 'queued', percent = 0, "
            "label = 'Waiting for your Mac', error = NULL, found = NULL, created_at = excluded.created_at, "
            "updated_at = excluded.updated_at, priority = excluded.priority",
            (item_id, body.get("name"), now, now, now),
        )
        conn.commit()
    return jsonify({"status": "queued"}), 202


@app.route("/api/process/<item_id>", methods=["DELETE"])
def process_cancel(item_id):
    """Takes a movie back out of the queue (a running scan stops at its next report)."""
    with get_db() as conn:
        conn.execute("DELETE FROM process_jobs WHERE item_id = ?", (item_id,))
        conn.commit()
    return "", 204


@app.route("/api/process/<item_id>/progress", methods=["POST"])
def process_progress(item_id):
    body = request.json or {}
    with get_db() as conn:
        cur = conn.execute(
            "UPDATE process_jobs SET percent = ?, label = ?, updated_at = ? "
            "WHERE item_id = ? AND status = 'running'",
            (int(body.get("percent", 0)), body.get("label", ""), time.time(), item_id),
        )
        conn.commit()
    # 410 tells the worker the job was cancelled out from under it.
    return ("", 200) if cur.rowcount else ("", 410)


@app.route("/api/process/<item_id>/fail", methods=["POST"])
def process_fail(item_id):
    body = request.json or {}
    with get_db() as conn:
        conn.execute(
            "UPDATE process_jobs SET status = 'error', error = ?, label = 'Failed', updated_at = ? WHERE item_id = ?",
            (str(body.get("error", "unknown error"))[:500], time.time(), item_id),
        )
        conn.commit()
    return "", 204


@app.route("/api/process/<item_id>/complete", methods=["POST"])
def process_complete(item_id):
    """
    Receives the detections: [{start, end, word, quote, category}] in seconds,
    already padded by the worker.

    Never deletes or changes anything already there. A re-scan only adds
    detections that don't overlap an existing segment, so switches the user
    has flipped and times they've nudged are safe. Profanity starts switched
    on; deity references, [optional] words and unverified finds start switched off — they're
    flagged for a decision rather than muted by default.
    """
    body = request.json or {}
    detections = body.get("detections", [])

    with get_db() as conn:
        existing = conn.execute(
            "SELECT start_ticks, end_ticks FROM segments WHERE item_id = ?", (item_id,)
        ).fetchall()

        added = 0
        for d in detections:
            start = int(round(float(d["start"]) * 10)) * 1_000_000
            end = int(round(float(d["end"]) * 10)) * 1_000_000
            if end <= start:
                continue
            if any(start < m["end_ticks"] + 5_000_000 and end > m["start_ticks"] - 5_000_000 for m in existing):
                continue
            category = d.get("category") or "profanity"
            verified = 0 if d.get("verified") is False else 1
            conn.execute(
                "INSERT INTO segments (id, item_id, type, start_ticks, end_ticks, source, note, enabled, quote, category, verified, confidence, evidence) "
                "VALUES (?, ?, 'Commercial', ?, ?, 'auto', ?, ?, ?, ?, ?, ?, ?)",
                (
                    str(uuid.uuid4()), item_id, start, end,
                    str(d.get("word", ""))[:60],
                    0 if (category in ("deity", "optional") or not verified) else 1,
                    str(d.get("quote", ""))[:400] or None,
                    category,
                    verified,
                    d.get("verify_confidence"),
                    d.get("evidence") if d.get("evidence") in ("both", "subtitles", "audio") else None,
                ),
            )
            added += 1

        conn.execute(
            "UPDATE process_jobs SET status = 'done', percent = 100, label = 'Done', found = ?, updated_at = ? "
            "WHERE item_id = ?",
            (added, time.time(), item_id),
        )
        conn.commit()
    return jsonify({"added": added})


@app.route("/api/segments/<segment_id>/enabled", methods=["PUT"])
def set_segment_enabled(segment_id):
    """Switches a segment on (censored) or off (left in) without losing it."""
    enabled = 1 if (request.json or {}).get("Enabled") else 0
    with get_db() as conn:
        cur = conn.execute("UPDATE segments SET enabled = ? WHERE id = ?", (enabled, segment_id))
        conn.commit()
    return ("", 204) if cur.rowcount else (jsonify({"error": "segment not found"}), 404)


# Subtitle formats that are pictures rather than text; the Mac reads them with OCR.
BITMAP_SUBTITLES = {"hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"}


@app.route("/api/process/<item_id>/subtitles", methods=["GET"])
def process_subtitles(item_id):
    """
    Streams the movie's English subtitles for cross-checking the scan: a .sup
    (picture subtitles, as on Blu-rays) or .srt (text). 404 if it has none.
    """
    try:
        local_path, _ = jellyfin_item_info(item_id)
    except Exception as exc:
        return jsonify({"error": str(exc)}), 502
    if not os.path.exists(local_path):
        return jsonify({"error": "source not found"}), 404

    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "s", "-show_entries",
         "stream=index,codec_name:stream_tags=language,title:stream_disposition=forced",
         "-of", "json", local_path],
        capture_output=True, text=True, timeout=120,
    )
    try:
        streams = json.loads(probe.stdout or "{}").get("streams", [])
    except ValueError:
        streams = []
    # The first full English track: not a forced-only one (foreign-dialogue signs).
    english = [
        (n, s) for n, s in enumerate(streams)
        if (s.get("tags", {}).get("language") or "eng").lower() in ("eng", "en")
        and not s.get("disposition", {}).get("forced")
    ]
    if not english:
        return jsonify({"error": "no subtitles"}), 404
    position, stream = english[0]
    codec = stream.get("codec_name", "")

    if codec in BITMAP_SUBTITLES:
        out_args, kind = ["-c:s", "copy", "-f", "sup"], "sup"
    else:
        out_args, kind = ["-c:s", "srt", "-f", "srt"], "srt"

    proc = subprocess.Popen(
        # -copyts keeps the track's own clock. Without it ffmpeg shifts a lone
        # subtitle stream so its first line is at 0:00, putting every line
        # early by however long the film runs before the first one (56 s on
        # The Sandlot), and breaking any comparison with the audio.
        ["ffmpeg", "-nostdin", "-v", "error", "-copyts", "-i", local_path, "-map", f"0:s:{position}", *out_args, "-"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )

    def generate():
        try:
            while True:
                chunk = proc.stdout.read(1 << 20)
                if not chunk:
                    break
                yield chunk
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait()

    return Response(generate(), mimetype="application/octet-stream",
                    headers={"X-Subtitle-Kind": kind, "X-Subtitle-Codec": codec})


@app.route("/api/process/<item_id>/audio", methods=["GET"])
def process_audio(item_id):
    """
    Streams the movie's audio for transcription: 16 kHz mono WAV.

    Surround sources use the centre channel alone. Dialogue is mixed almost
    entirely into it, so music and effects drop out — on Ant-Man this found
    the same words as the full mix plus three the mix missed.
    """
    try:
        local_path, _ = jellyfin_item_info(item_id)
    except Exception as exc:
        return jsonify({"error": str(exc)}), 502
    if not os.path.exists(local_path):
        return jsonify({"error": "source not found"}), 404
    return stream_speech_audio(local_path)


def stream_speech_audio(local_path):
    """16 kHz mono WAV of a file's speech: the centre channel of a surround track."""
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries",
         "stream=channels", "-of", "csv=p=0", local_path],
        capture_output=True, text=True, timeout=60,
    )
    try:
        channels = int(probe.stdout.strip().split(",")[0])
    except ValueError:
        channels = 2
    audio_filter = "pan=mono|c0=FC" if channels >= 6 else "pan=mono|c0=0.5*c0+0.5*c1" if channels == 2 else "anull"

    proc = subprocess.Popen(
        ["ffmpeg", "-nostdin", "-v", "error", "-i", local_path, "-map", "0:a:0",
         "-af", audio_filter, "-ar", "16000", "-c:a", "pcm_s16le", "-f", "wav", "-"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )

    def generate():
        try:
            while True:
                chunk = proc.stdout.read(1 << 20)
                if not chunk:
                    break
                yield chunk
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait()

    return Response(generate(), mimetype="audio/wav", headers={"X-Audio-Channels": str(channels)})




# ── Listening to the finished copy ───────────────────────────────────────────
#
# DECISION (2026-10): the scan finds words in the *original* and plans mutes;
# nothing proved the finished file was clean. This sends the built copy back to
# the Mac, which transcribes it and reports any word from the word list that is
# still audible. It is the direct test of the result — it would have caught the
# two Ant-Man words that were never marked.

def _skip_ranges(segments, duration):
    """The stretches the build cuts out, padded and merged exactly as it does."""
    ranges = []
    for s in sorted((s for s in segments if s["type"] != "Commercial"), key=lambda s: s["start"]):
        start = max(0.0, s["start"] - CUT_PAD_SECONDS)
        end = min(duration, s["end"] + CUT_PAD_SECONDS)
        if ranges and start <= ranges[-1][1]:
            ranges[-1] = (ranges[-1][0], max(ranges[-1][1], end))
        else:
            ranges.append((start, end))
    return ranges


def copy_time_to_original(t, ranges):
    """Time in the built copy -> time in the original. Approximate after a cut:
    stream-copy cuts land on keyframes, so the copy drifts a little per cut."""
    shift = 0.0
    for start, end in ranges:
        if t + shift >= start:
            shift += end - start
        else:
            break
    return t + shift


def _audit_json(row):
    if row is None:
        return {"state": "none"}
    out = {"state": row["status"], "percent": row["percent"], "label": row["label"], "error": row["error"]}
    if row["status"] != "done":
        return out
    name = current_filtered_name(row["item_id"])
    if name != row["copy_name"] or not (FILTERED_DIR / row["copy_name"]).exists():
        return {"state": "stale"}

    result = json.loads(row["result"] or "{}")
    try:
        _, duration = jellyfin_item_info(row["item_id"])
    except Exception:
        duration = 0
    ranges = _skip_ranges(get_item_segments(row["item_id"]), duration)
    with get_db() as conn:
        left_in = [
            ((r["start_ticks"] / 1e7), (r["note"] or "").strip().lower())
            for r in conn.execute(
                "SELECT start_ticks, note FROM segments WHERE item_id = ? AND enabled = 0", (row["item_id"],)
            )
        ]

    hits = []
    for h in result.get("hits", []):
        original = copy_time_to_original(float(h["copy_time"]), ranges)
        word = str(h.get("word", "")).strip().lower()
        on_purpose = any(abs(original - t) < 30 and (w == word or w in word or word in w) for t, w in left_in)
        kind = "left_in" if on_purpose else ("maybe" if h.get("verified") is False else "missed")
        hits.append({**h, "original_time": round(original, 1), "kind": kind})
    out["hits"] = hits
    out["missed"] = sum(1 for h in hits if h["kind"] == "missed")
    out["maybe"] = sum(1 for h in hits if h["kind"] == "maybe")
    out["left_in"] = sum(1 for h in hits if h["kind"] == "left_in")
    out["finished_at"] = row["updated_at"]
    return out


@app.route("/api/audit/<item_id>", methods=["GET"])
def audit_status(item_id):
    with get_db() as conn:
        row = conn.execute("SELECT * FROM audit_jobs WHERE item_id = ?", (item_id,)).fetchone()
    return jsonify(_audit_json(row))


@app.route("/api/audit/<item_id>", methods=["POST"])
def audit_queue(item_id):
    """Queues a listen to the movie's built copy. The copy has to exist."""
    name_hint = (request.get_json(silent=True) or {}).get("name")
    name = current_filtered_name(item_id)
    if name is None or not (FILTERED_DIR / name).exists():
        return jsonify({"error": "Build the filtered copy first."}), 409
    now = time.time()
    with get_db() as conn:
        row = conn.execute("SELECT status FROM audit_jobs WHERE item_id = ?", (item_id,)).fetchone()
        if row is not None and row["status"] in ("queued", "running"):
            return jsonify({"state": row["status"]})
        conn.execute(
            "INSERT INTO audit_jobs (item_id, copy_name, status, percent, label, error, result, created_at, updated_at, name) "
            "VALUES (?, ?, 'queued', 0, 'Waiting for your Mac', NULL, NULL, ?, ?, ?) "
            "ON CONFLICT(item_id) DO UPDATE SET copy_name = excluded.copy_name, status = 'queued', percent = 0, "
            "label = 'Waiting for your Mac', error = NULL, result = NULL, created_at = excluded.created_at, "
            "updated_at = excluded.updated_at, name = COALESCE(excluded.name, audit_jobs.name)",
            (item_id, name, now, now, name_hint),
        )
        conn.commit()
    return jsonify({"state": "queued"}), 202


@app.route("/api/audit/<item_id>", methods=["DELETE"])
def audit_cancel(item_id):
    with get_db() as conn:
        conn.execute("DELETE FROM audit_jobs WHERE item_id = ?", (item_id,))
        conn.commit()
    return "", 204


@app.route("/api/audit-next", methods=["GET"])
def audit_next():
    """Called by the Mac worker. Claims the oldest queued check, if any."""
    global _worker_last_seen
    _worker_last_seen = time.time()
    now = time.time()
    with get_db() as conn:
        conn.execute(
            "UPDATE audit_jobs SET status = 'queued', label = 'Waiting', updated_at = ? "
            "WHERE status = 'running' AND updated_at < ?",
            (now, now - STALE_RUNNING_SECONDS),
        )
        row = conn.execute(
            "SELECT item_id FROM audit_jobs WHERE status = 'queued' ORDER BY created_at LIMIT 1"
        ).fetchone()
        if row is None:
            conn.commit()
            return "", 204
        conn.execute(
            "UPDATE audit_jobs SET status = 'running', percent = 0, label = 'Starting', error = NULL, updated_at = ? "
            "WHERE item_id = ?",
            (now, row["item_id"]),
        )
        conn.commit()
    return jsonify({"item_id": row["item_id"], "name": row["item_id"]})


@app.route("/api/audit/<item_id>/progress", methods=["POST"])
def audit_progress(item_id):
    body = request.json or {}
    with get_db() as conn:
        cur = conn.execute(
            "UPDATE audit_jobs SET percent = ?, label = ?, updated_at = ? WHERE item_id = ? AND status = 'running'",
            (int(body.get("percent", 0)), body.get("label", ""), time.time(), item_id),
        )
        conn.commit()
    return ("", 200) if cur.rowcount else ("", 410)


@app.route("/api/audit/<item_id>/fail", methods=["POST"])
def audit_fail(item_id):
    body = request.json or {}
    with get_db() as conn:
        conn.execute(
            "UPDATE audit_jobs SET status = 'error', error = ?, label = 'Failed', updated_at = ? WHERE item_id = ?",
            (str(body.get("error", "unknown error"))[:500], time.time(), item_id),
        )
        conn.commit()
    return "", 204


@app.route("/api/audit/<item_id>/complete", methods=["POST"])
def audit_complete(item_id):
    body = request.json or {}
    hits = [
        {
            "word": str(h.get("word", ""))[:60],
            "category": h.get("category") or "profanity",
            "quote": str(h.get("quote", ""))[:400],
            "copy_time": float(h["copy_time"]),
            "verified": h.get("verified") is not False,
            "confidence": h.get("verify_confidence"),
        }
        for h in body.get("hits", [])
    ]
    with get_db() as conn:
        conn.execute(
            "UPDATE audit_jobs SET status = 'done', percent = 100, label = 'Done', result = ?, updated_at = ? "
            "WHERE item_id = ?",
            (json.dumps({"hits": hits}), time.time(), item_id),
        )
        conn.commit()
    return "", 204


@app.route("/api/audit/<item_id>/audio", methods=["GET"])
def audit_audio(item_id):
    """The built copy's speech, for the check."""
    with get_db() as conn:
        row = conn.execute("SELECT copy_name FROM audit_jobs WHERE item_id = ?", (item_id,)).fetchone()
    if row is None:
        return jsonify({"error": "no check queued"}), 404
    path = FILTERED_DIR / row["copy_name"]
    if not path.exists():
        return jsonify({"error": "copy not found"}), 404
    return stream_speech_audio(str(path))


# ── The queue page ────────────────────────────────────────────────────────────

FINISHED_JOB_DAYS = 3


@app.route("/api/queue", methods=["GET"])
def queue_list():
    """Everything the Mac is doing or has been asked to do, in the order it will run."""
    now = time.time()
    cutoff = now - FINISHED_JOB_DAYS * 86400
    with get_db() as conn:
        scans = conn.execute("SELECT * FROM process_jobs ORDER BY COALESCE(priority, created_at), created_at").fetchall()
        listens = conn.execute("SELECT * FROM audit_jobs ORDER BY created_at").fetchall()
        credit_reads = conn.execute("SELECT * FROM credit_jobs ORDER BY created_at").fetchall()

    def row(kind, r, name):
        return {
            "item_id": r["item_id"], "kind": kind, "name": name or r["item_id"],
            "status": r["status"], "percent": r["percent"], "label": r["label"], "error": r["error"],
            "found": r["found"] if kind == "scan" else None, "updated_at": r["updated_at"],
        }

    jobs = (
        [row("scan", r, r["name"]) for r in scans]
        + [row("listen", r, r["name"]) for r in listens]
        + [row("credits", r, r["name"]) for r in credit_reads]
    )
    active = [j for j in jobs if j["status"] in ("running", "queued")]
    # The running one first, then the waiting scans in order, then waiting listens.
    active.sort(key=lambda j: (j["status"] != "running", {"scan": 0, "listen": 1, "credits": 2}.get(j["kind"], 3)))
    finished = sorted(
        (j for j in jobs if j["status"] not in ("running", "queued") and j["updated_at"] >= cutoff),
        key=lambda j: -j["updated_at"],
    )
    place = 0
    for j in active:
        if j["status"] == "queued" and j["kind"] == "scan":
            place += 1
            j["place"] = place
    return jsonify({"online": worker_online(), "jobs": active + finished})


@app.route("/api/queue/order", methods=["POST"])
def queue_order():
    """Sets the order of the waiting scans: {order: [item_id, ...]} first to last."""
    order = [str(i) for i in (request.json or {}).get("order", [])]
    base = time.time() - 365 * 86400
    with get_db() as conn:
        for n, item_id in enumerate(order):
            conn.execute(
                "UPDATE process_jobs SET priority = ? WHERE item_id = ? AND status = 'queued'",
                (base + n, item_id),
            )
        conn.commit()
    return "", 204


@app.route("/api/queue/clear-finished", methods=["POST"])
def queue_clear_finished():
    """Tidies the list: forgets finished and failed jobs. Marks found are untouched."""
    with get_db() as conn:
        conn.execute("DELETE FROM process_jobs WHERE status NOT IN ('queued', 'running')")
        conn.execute("DELETE FROM audit_jobs WHERE status NOT IN ('queued', 'running')")
        conn.execute("DELETE FROM credit_jobs WHERE status NOT IN ('queued', 'running')")
        conn.commit()
    return "", 204


@app.route("/api/item/<item_id>", methods=["GET"])
def item_info(item_id):
    """Name-free basics for opening a movie from the queue."""
    try:
        _, duration = jellyfin_item_info(item_id)
    except Exception as exc:
        return jsonify({"error": str(exc)}), 502
    return jsonify({"RunTimeTicks": int(duration * 10_000_000)})


# ── Undo for deleted segments ─────────────────────────────────────────────────

TRASH_KEEP_SECONDS = 30 * 86400


def _trash_label(row):
    seg = json.loads(row["row_json"])
    secs = seg["start_ticks"] / 1e7
    when = f"{int(secs // 3600)}:{int(secs % 3600 // 60):02d}:{int(secs % 60):02d}"
    kind = "mute" if seg["type"] == "Commercial" else "skip"
    return f"{seg.get('note') or kind} at {when}"


@app.route("/api/segments-trash/<item_id>", methods=["GET"])
def trash_list(item_id):
    now = time.time()
    with get_db() as conn:
        conn.execute("DELETE FROM segment_trash WHERE deleted_at < ?", (now - TRASH_KEEP_SECONDS,))
        rows = conn.execute(
            "SELECT * FROM segment_trash WHERE item_id = ? ORDER BY deleted_at DESC", (item_id,)
        ).fetchall()
        conn.commit()
    return jsonify({"Items": [
        {"TrashId": r["trash_id"], "Label": _trash_label(r), "DeletedAt": r["deleted_at"]} for r in rows
    ]})


@app.route("/api/segments-trash/<trash_id>/restore", methods=["POST"])
def trash_restore(trash_id):
    """Puts a deleted segment back exactly as it was, same id and all."""
    with get_db() as conn:
        row = conn.execute("SELECT * FROM segment_trash WHERE trash_id = ?", (trash_id,)).fetchone()
        if row is None:
            return jsonify({"error": "nothing to restore"}), 404
        seg = json.loads(row["row_json"])
        columns = list(seg.keys())
        conn.execute(
            f"INSERT OR REPLACE INTO segments ({', '.join(columns)}) VALUES ({', '.join('?' for _ in columns)})",
            [seg[c] for c in columns],
        )
        conn.execute("DELETE FROM segment_trash WHERE trash_id = ?", (trash_id,))
        conn.commit()
    return jsonify({"Id": seg["id"], "Label": _trash_label(row)})


# ── Skip intro / skip credits ─────────────────────────────────────────────────
#
# DECISION (2026-10): the apps show a "Skip Intro" or "Skip Credits" button
# while playback is inside one of these regions. Nothing is cut or muted; it is
# only an offer. Two detectors fill the table:
#   * TV shows: the theme tune is the same audio in every episode, so the
#     server fingerprints the start (and end) of each episode and finds the
#     stretch they share. Runs here, on the Pi, in a couple of seconds a show.
#   * Movies: end credits and opening credits are text on screen. The Pi pulls
#     a few small frames, the Mac reads the text on them and works out where the
#     credits are, including the gaps for mid- and post-credits scenes.
# Anything a person edits becomes source 'manual' and is never replaced.

SKIP_KINDS = ("intro", "credits")


def _offer_json(row):
    return {
        "Id": row["id"], "ItemId": row["item_id"], "Kind": row["kind"],
        "StartTicks": row["start_ticks"], "EndTicks": row["end_ticks"],
        "Source": row["source"], "Enabled": bool(row["enabled"]),
        "Confidence": row["confidence"], "Note": row["note"],
    }


@app.route("/api/skip-offers/<item_id>", methods=["GET"])
def skip_offers_list(item_id):
    # The apps call this without `all` and must only ever see switched-on offers.
    include_all = request.args.get("all") == "1"
    with get_db() as conn:
        rows = conn.execute(
            "SELECT * FROM skip_offers WHERE item_id = ? " + ("" if include_all else "AND enabled = 1 ")
            + "ORDER BY start_ticks", (item_id,),
        ).fetchall()
    return jsonify({"Items": [_offer_json(r) for r in rows]})


@app.route("/api/skip-offers", methods=["POST"])
def skip_offers_create():
    body = request.json or {}
    if body.get("Kind") not in SKIP_KINDS or int(body.get("EndTicks", 0)) <= int(body.get("StartTicks", 0)):
        return jsonify({"error": "bad offer"}), 400
    offer_id = str(uuid.uuid4())
    with get_db() as conn:
        conn.execute(
            "INSERT INTO skip_offers (id, item_id, kind, start_ticks, end_ticks, source, enabled) "
            "VALUES (?, ?, ?, ?, ?, 'manual', 1)",
            (offer_id, body["ItemId"], body["Kind"], int(body["StartTicks"]), int(body["EndTicks"])),
        )
        conn.commit()
    return jsonify({"Id": offer_id}), 201


@app.route("/api/skip-offers/<offer_id>", methods=["PUT"])
def skip_offers_update(offer_id):
    body = request.json or {}
    if body.get("Kind") not in SKIP_KINDS or int(body.get("EndTicks", 0)) <= int(body.get("StartTicks", 0)):
        return jsonify({"error": "bad offer"}), 400
    with get_db() as conn:
        # Edited by hand: from now on a re-run of detection leaves it alone.
        cur = conn.execute(
            "UPDATE skip_offers SET kind = ?, start_ticks = ?, end_ticks = ?, source = 'manual' WHERE id = ?",
            (body["Kind"], int(body["StartTicks"]), int(body["EndTicks"]), offer_id),
        )
        conn.commit()
    return ("", 204) if cur.rowcount else (jsonify({"error": "not found"}), 404)


@app.route("/api/skip-offers/<offer_id>/enabled", methods=["PUT"])
def skip_offers_enabled(offer_id):
    enabled = 1 if (request.json or {}).get("Enabled") else 0
    with get_db() as conn:
        cur = conn.execute("UPDATE skip_offers SET enabled = ? WHERE id = ?", (enabled, offer_id))
        conn.commit()
    return ("", 204) if cur.rowcount else (jsonify({"error": "not found"}), 404)


@app.route("/api/skip-offers/<offer_id>", methods=["DELETE"])
def skip_offers_delete(offer_id):
    with get_db() as conn:
        conn.execute("DELETE FROM skip_offers WHERE id = ?", (offer_id,))
        conn.commit()
    return "", 204


def store_auto_offers(item_id, kinds, offers):
    """
    Replaces this item's detected offers of the given kinds with `offers`
    ([{kind, start, end, confidence, note}], seconds). Offers a person has
    edited or added (source 'manual') stay, and a detected offer that overlaps
    one is dropped rather than doubled up.
    """
    with get_db() as conn:
        conn.execute(
            f"DELETE FROM skip_offers WHERE item_id = ? AND source = 'auto' AND kind IN ({','.join('?' for _ in kinds)})",
            (item_id, *kinds),
        )
        manual = conn.execute(
            "SELECT kind, start_ticks, end_ticks FROM skip_offers WHERE item_id = ?", (item_id,)
        ).fetchall()
        added = 0
        for o in offers:
            start, end = int(round(o["start"] * 10)) * 1_000_000, int(round(o["end"] * 10)) * 1_000_000
            if end <= start or o["kind"] not in SKIP_KINDS:
                continue
            if any(m["kind"] == o["kind"] and start < m["end_ticks"] and end > m["start_ticks"] for m in manual):
                continue
            conn.execute(
                "INSERT INTO skip_offers (id, item_id, kind, start_ticks, end_ticks, source, enabled, confidence, note) "
                "VALUES (?, ?, ?, ?, ?, 'auto', 1, ?, ?)",
                (str(uuid.uuid4()), item_id, o["kind"], start, end, o.get("confidence"), (o.get("note") or "")[:120] or None),
            )
            added += 1
        conn.commit()
    return added


# --- TV shows: find the theme tune by audio fingerprint ---

CHROMAPRINT_ITEM_SECONDS = 0.1238          # one fingerprint value per this much audio
_skip_series_jobs = {}                      # series_id -> {"state", "done", "total", "found", "error"}


def _popcount(x):
    import numpy as np
    x = x - ((x >> 1) & np.uint32(0x55555555))
    x = (x & np.uint32(0x33333333)) + ((x >> 2) & np.uint32(0x33333333))
    x = (x + (x >> 4)) & np.uint32(0x0F0F0F0F)
    return (x * np.uint32(0x01010101)) >> np.uint32(24)


def _fingerprint(path, seconds, tail=False):
    import numpy as np
    cmd = ["ffmpeg", "-nostdin", "-v", "error"]
    cmd += ["-sseof", f"-{seconds}", "-i", path] if tail else ["-t", str(seconds), "-i", path]
    cmd += ["-vn", "-ac", "1", "-ar", "11025", "-f", "chromaprint", "-fp_format", "raw", "-"]
    out = subprocess.run(cmd, capture_output=True, timeout=300).stdout
    return np.frombuffer(out, dtype="<u4").copy()


def _longest_shared(a, b, max_shift_seconds=150, min_run_seconds=8, good_bits=9):
    """
    The longest stretch two fingerprints have in common, tolerating a small
    offset between them: (a_start, a_end, b_start, b_end) in seconds, or None.
    """
    import numpy as np
    item = CHROMAPRINT_ITEM_SECONDS
    max_shift = int(max_shift_seconds / item)
    min_run = int(min_run_seconds / item)
    best = None
    for shift in range(-max_shift, max_shift + 1):
        i0, i1 = max(0, -shift), min(len(a), len(b) - shift)
        if i1 - i0 < min_run:
            continue
        ok = _popcount(a[i0:i1] ^ b[i0 + shift:i1 + shift]) <= good_bits
        if int(ok.sum()) < min_run:
            continue
        # longest run of matches, bridging gaps of up to 3 values
        edges = np.flatnonzero(ok)
        run_start = prev = edges[0]
        for e in edges[1:]:
            if e - prev > 4:
                if (prev - run_start) >= min_run and (best is None or prev - run_start > best[0]):
                    best = (prev - run_start, i0 + run_start, i0 + prev, shift)
                run_start = e
            prev = e
        if (prev - run_start) >= min_run and (best is None or prev - run_start > best[0]):
            best = (prev - run_start, i0 + run_start, i0 + prev, shift)
    if best is None:
        return None
    _, s, e, shift = best
    return s * item, e * item, (s + shift) * item, (e + shift) * item


def _consensus(episode_prints, index, partners):
    """The shared stretch in one episode, from agreement with several others."""
    import statistics
    me = episode_prints[index]
    spans = []
    for p in partners:
        found = _longest_shared(me, episode_prints[p])
        if found:
            spans.append(found[:2])
    needed = 1 if len(partners) == 1 else 2
    if len(spans) < needed:
        return None

    def middle(items):
        return statistics.median(s for s, _ in items), statistics.median(e for _, e in items)

    start, end = middle(spans)
    # Partners have to agree on roughly the same stretch; drop any that don't.
    agreeing = [(s, e) for s, e in spans if abs(s - start) <= 3 and abs(e - end) <= 3]
    if len(agreeing) < needed:
        return None
    start, end = middle(agreeing)
    return start, end, len(agreeing) / len(partners)


def detect_series_skips(series_id):
    job = _skip_series_jobs[series_id] = {"state": "running", "done": 0, "total": 0, "found": 0, "error": None}
    try:
        r = requests.get(
            f"{JELLYFIN_URL}/Items", headers=jf_headers(), timeout=20,
            params={"ParentId": series_id, "IncludeItemTypes": "Episode", "Recursive": "true",
                    "Fields": "Path", "SortBy": "ParentIndexNumber,IndexNumber", "Limit": "2000"},
        )
        r.raise_for_status()
        seasons = {}
        for ep in r.json().get("Items", []):
            path = ep.get("Path") or ""
            if path.startswith(JELLYFIN_PATH_PREFIX):
                path = LOCAL_MEDIA_PREFIX + path[len(JELLYFIN_PATH_PREFIX):]
            if os.path.exists(path) and ep.get("RunTimeTicks"):
                seasons.setdefault(ep.get("ParentIndexNumber"), []).append(
                    {"id": ep["Id"], "path": path, "duration": ep["RunTimeTicks"] / 1e7}
                )
        job["total"] = sum(len(v) for v in seasons.values()) * 2

        HEAD, TAIL = 300, 240
        collected = {"intro": [], "credits": []}      # kind -> [(episode id, start, end, agreement)]
        for episodes_in_season in seasons.values():
            if len(episodes_in_season) < 2:
                job["done"] += len(episodes_in_season) * 2
                continue
            for part, kind in (("head", "intro"), ("tail", "credits")):
                prints = []
                for ep in episodes_in_season:
                    prints.append(_fingerprint(ep["path"], HEAD if part == "head" else TAIL, tail=(part == "tail")))
                    job["done"] += 1
                n = len(prints)
                for i, ep in enumerate(episodes_in_season):
                    # up to four other episodes, spread through the season
                    others = [j for j in range(n) if j != i]
                    step = max(1, len(others) // 4)
                    partners = others[::step][:4]
                    got = _consensus(prints, i, partners)
                    if got is None:
                        store_auto_offers(ep["id"], [kind], [])
                        continue
                    start, end, agree = got
                    if part == "tail":
                        base = max(0.0, ep["duration"] - TAIL)
                        start, end = base + start, base + end
                    if not (8 <= end - start <= 180):
                        store_auto_offers(ep["id"], [kind], [])
                        continue
                    collected[kind].append((ep["id"], max(0.0, start), end, agree))

        for kind, rows in collected.items():
            adjusted_ids = set()
            solid = [r for r in rows if r[3] >= 0.75]
            if kind == "intro" and len(solid) >= 5:
                # A few episodes end the theme on a different word (Bluey's "Bingo"
                # says its own name instead of "Bluey"), so only the shared part
                # matches. Their theme starts where everyone's does and runs the
                # same length, so give them the show's usual ending.
                import statistics
                typical_start = statistics.median(r[1] for r in solid)
                typical_end = statistics.median(r[2] for r in solid)
                typical_length = typical_end - typical_start
                fixed = []
                for ep_id, start, end, agree in rows:
                    if abs(start - typical_start) <= 3 and end < typical_end - 3 and (end - start) >= 0.5 * typical_length:
                        end = typical_end
                        adjusted_ids.add(ep_id)
                    fixed.append((ep_id, start, end, agree))
                rows = fixed
            for ep_id, start, end, agree in rows:
                note = "theme tune found in other episodes"
                if ep_id in adjusted_ids:
                    note = "theme tune; ending matched to the show's usual intro"
                job["found"] += store_auto_offers(
                    ep_id, [kind],
                    [{"kind": kind, "start": start, "end": end, "confidence": round(agree, 2), "note": note}],
                )
        job["state"] = "done"
    except Exception as exc:
        job["state"] = "error"
        job["error"] = f"{type(exc).__name__}: {exc}"[:200]
        print(f"[ClearFin] skip detection failed for {series_id}: {job['error']}", flush=True)


@app.route("/api/skip-detect/series/<series_id>", methods=["POST"])
def skip_detect_series(series_id):
    existing = _skip_series_jobs.get(series_id)
    if existing and existing["state"] == "running":
        return jsonify(existing), 202
    threading.Thread(target=detect_series_skips, args=(series_id,), daemon=True).start()
    time.sleep(0.2)
    return jsonify(_skip_series_jobs.get(series_id, {"state": "running"})), 202


@app.route("/api/skip-detect/series/<series_id>", methods=["GET"])
def skip_detect_series_status(series_id):
    return jsonify(_skip_series_jobs.get(series_id, {"state": "none"}))


# --- Movies: credits found by reading the text on screen (the Mac does the reading) ---

CREDIT_FRAME_REGIONS = {
    # (share of the film, longest stretch in seconds) to look at
    "start": (0.12, 10 * 60),      # opening credits can follow a short cold open
    "end": (0.25, 14 * 60),
}
CREDIT_FRAME_EVERY_SECONDS = 2     # a steady grid, so busy or stylized credits aren't missed between keyframes


@app.route("/api/credits/<item_id>/frames", methods=["GET"])
def credits_frames(item_id):
    """
    A tar of small still frames (one every couple of seconds) from the start or end of the
    film, plus times.txt with each frame's time and brightness, for the Mac to
    read. About 8 MB a part, so it is cheap enough to fetch over a phone hotspot.
    """
    part = request.args.get("part", "end")
    if part not in CREDIT_FRAME_REGIONS:
        return jsonify({"error": "part must be start or end"}), 400
    try:
        local_path, duration = jellyfin_item_info(item_id)
    except Exception as exc:
        return jsonify({"error": str(exc)}), 502
    if not os.path.exists(local_path) or duration <= 0:
        return jsonify({"error": "source not found"}), 404

    share, longest = CREDIT_FRAME_REGIONS[part]
    span = min(duration * share, longest)
    begin = 0.0 if part == "start" else duration - span

    tmp = tempfile.mkdtemp(dir=str(FILTERED_DIR))
    try:
        proc = subprocess.run(
            ["nice", "-n", "19", "ffmpeg", "-nostdin", "-v", "info", "-ss", f"{begin:.1f}", "-t", f"{span:.1f}",
             "-i", local_path, "-an", "-sn",
             "-vf", f"fps=1/{CREDIT_FRAME_EVERY_SECONDS},scale=480:270,showinfo", "-q:v", "7",
             os.path.join(tmp, "%05d.jpg")],
            capture_output=True, text=True, timeout=900,
        )
        times = []
        for m in re.finditer(r"pts_time:([\d.]+).*?mean:\[(\d+)", proc.stderr):
            times.append((begin + float(m.group(1)), int(m.group(2))))
        frames = sorted(f for f in os.listdir(tmp) if f.endswith(".jpg"))
        count = min(len(frames), len(times))
        with open(os.path.join(tmp, "times.txt"), "w") as f:
            for (t, luma), name in zip(times[:count], frames[:count]):
                f.write(f"{name} {t:.2f} {luma}\n")
        archive = os.path.join(tmp, "frames.tar")
        subprocess.run(["tar", "cf", archive, "-C", tmp, "times.txt", *frames[:count]], check=True, timeout=120)
        with open(archive, "rb") as f:
            data = f.read()
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    return Response(data, mimetype="application/x-tar", headers={"X-Frame-Count": str(count), "X-Span-Start": f"{begin:.1f}", "X-Duration": f"{duration:.1f}"})


@app.route("/api/credits/<item_id>", methods=["GET"])
def credits_status(item_id):
    with get_db() as conn:
        row = conn.execute("SELECT * FROM credit_jobs WHERE item_id = ?", (item_id,)).fetchone()
    return jsonify({"state": "none"} if row is None else {
        "state": row["status"], "percent": row["percent"], "label": row["label"], "error": row["error"], "found": row["found"],
    })


@app.route("/api/credits/<item_id>", methods=["POST"])
def credits_queue(item_id):
    name = (request.get_json(silent=True) or {}).get("name")
    now = time.time()
    with get_db() as conn:
        row = conn.execute("SELECT status FROM credit_jobs WHERE item_id = ?", (item_id,)).fetchone()
        if row is not None and row["status"] in ("queued", "running"):
            return jsonify({"state": row["status"]})
        conn.execute(
            "INSERT INTO credit_jobs (item_id, name, status, percent, label, error, found, created_at, updated_at) "
            "VALUES (?, ?, 'queued', 0, 'Waiting for your Mac', NULL, NULL, ?, ?) "
            "ON CONFLICT(item_id) DO UPDATE SET name = excluded.name, status = 'queued', percent = 0, "
            "label = 'Waiting for your Mac', error = NULL, found = NULL, created_at = excluded.created_at, updated_at = excluded.updated_at",
            (item_id, name, now, now),
        )
        conn.commit()
    return jsonify({"state": "queued"}), 202


@app.route("/api/credits/<item_id>", methods=["DELETE"])
def credits_cancel(item_id):
    with get_db() as conn:
        conn.execute("DELETE FROM credit_jobs WHERE item_id = ?", (item_id,))
        conn.commit()
    return "", 204


@app.route("/api/credits-next", methods=["GET"])
def credits_next():
    global _worker_last_seen
    _worker_last_seen = time.time()
    now = time.time()
    with get_db() as conn:
        conn.execute(
            "UPDATE credit_jobs SET status = 'queued', label = 'Waiting', updated_at = ? WHERE status = 'running' AND updated_at < ?",
            (now, now - STALE_RUNNING_SECONDS),
        )
        row = conn.execute("SELECT item_id, name FROM credit_jobs WHERE status = 'queued' ORDER BY created_at LIMIT 1").fetchone()
        if row is None:
            conn.commit()
            return "", 204
        conn.execute(
            "UPDATE credit_jobs SET status = 'running', percent = 0, label = 'Starting', error = NULL, updated_at = ? WHERE item_id = ?",
            (now, row["item_id"]),
        )
        conn.commit()
    return jsonify({"item_id": row["item_id"], "name": row["name"] or row["item_id"]})


@app.route("/api/credits/<item_id>/progress", methods=["POST"])
def credits_progress(item_id):
    body = request.json or {}
    with get_db() as conn:
        cur = conn.execute(
            "UPDATE credit_jobs SET percent = ?, label = ?, updated_at = ? WHERE item_id = ? AND status = 'running'",
            (int(body.get("percent", 0)), body.get("label", ""), time.time(), item_id),
        )
        conn.commit()
    return ("", 200) if cur.rowcount else ("", 410)


@app.route("/api/credits/<item_id>/fail", methods=["POST"])
def credits_fail(item_id):
    body = request.json or {}
    with get_db() as conn:
        conn.execute(
            "UPDATE credit_jobs SET status = 'error', error = ?, label = 'Failed', updated_at = ? WHERE item_id = ?",
            (str(body.get("error", "unknown error"))[:500], time.time(), item_id),
        )
        conn.commit()
    return "", 204


@app.route("/api/credits/<item_id>/complete", methods=["POST"])
def credits_complete(item_id):
    body = request.json or {}
    offers = [
        {"kind": o.get("kind"), "start": float(o["start"]), "end": float(o["end"]),
         "confidence": o.get("confidence"), "note": o.get("note")}
        for o in body.get("offers", [])
    ]
    added = store_auto_offers(item_id, ["intro", "credits"], offers)
    with get_db() as conn:
        conn.execute(
            "UPDATE credit_jobs SET status = 'done', percent = 100, label = 'Done', found = ?, updated_at = ? WHERE item_id = ?",
            (added, time.time(), item_id),
        )
        conn.commit()
    return jsonify({"added": added})


# ── Backups of every mark, safe from Jellyfin changes ──────────────────────────
#
# DECISION (2026-11): all marks and skip buttons are filed under Jellyfin's
# internal ID for each movie. If an upgrade ever changed those IDs, the marks
# would still be in the database but attached to movies that no longer exist.
# So every night each marked movie is also written down by its FILE PATH, title
# and year, which Jellyfin upgrades don't touch, alongside a copy of the
# database. /api/admin/relink uses the file paths to re-attach everything to
# whatever IDs Jellyfin gives the movies afterwards.

BACKUP_DIR = FILTERED_DIR / "_backups"
BACKUP_KEEP = 30
BACKUP_HOUR_UTC = 9            # about 4 in the morning at home


def _item_details(ids):
    """{id: {path, name, year, type, runtime_ticks}} from Jellyfin, for ids."""
    out = {}
    ids = list(ids)
    for i in range(0, len(ids), 40):
        chunk = ids[i:i + 40]
        r = requests.get(
            f"{JELLYFIN_URL}/Items", headers=jf_headers(), timeout=30,
            params={"Ids": ",".join(chunk), "Fields": "Path,ProductionYear,RunTimeTicks", "Recursive": "true"},
        )
        r.raise_for_status()
        for it in r.json().get("Items", []):
            out[it["Id"]] = {
                "path": it.get("Path"), "name": it.get("Name"), "year": it.get("ProductionYear"),
                "type": it.get("Type"), "runtime_ticks": it.get("RunTimeTicks"),
                "series": it.get("SeriesName"), "season": it.get("ParentIndexNumber"), "episode": it.get("IndexNumber"),
            }
    return out


def export_marks():
    """Everything a person made or confirmed, by file path as well as by ID."""
    with get_db() as conn:
        segments = [dict(r) for r in conn.execute("SELECT * FROM segments")]
        offers = [dict(r) for r in conn.execute("SELECT * FROM skip_offers")]
        names = [dict(r) for r in conn.execute("SELECT * FROM device_names")]
        locks = [dict(r) for r in conn.execute("SELECT * FROM device_locks")]
    ids = sorted({r["item_id"] for r in segments} | {r["item_id"] for r in offers})
    try:
        details = _item_details(ids)
    except Exception as exc:
        details = {}
        print(f"[ClearFin] backup: could not read Jellyfin details: {exc}", flush=True)

    items = []
    for item_id in ids:
        d = details.get(item_id, {})
        items.append({
            "item_id": item_id, **d,
            "segments": [r for r in segments if r["item_id"] == item_id],
            "skip_offers": [r for r in offers if r["item_id"] == item_id],
        })
    return {
        "exported_at": time.time(), "format": 1,
        "jellyfin_url": JELLYFIN_URL,
        "items": items, "device_names": names, "device_locks": locks,
    }


def write_backup():
    """Writes tonight's export and a snapshot of the database; keeps the last few weeks."""
    BACKUP_DIR.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime("%Y%m%d-%H%M")
    export_path = BACKUP_DIR / f"marks-{stamp}.json"
    export_path.write_text(json.dumps(export_marks(), indent=1))
    db_path = BACKUP_DIR / f"segments-{stamp}.db"
    with get_db() as source:
        target = sqlite3.connect(str(db_path))
        source.backup(target)
        target.close()
    for pattern in ("marks-*.json", "segments-*.db"):
        for old in sorted(BACKUP_DIR.glob(pattern))[:-BACKUP_KEEP]:
            old.unlink(missing_ok=True)
    print(f"[ClearFin] backup written: {export_path.name}", flush=True)
    return export_path, db_path


def _backup_loop():
    last_day = None
    while True:
        now = time.gmtime()
        if now.tm_hour >= BACKUP_HOUR_UTC and last_day != now.tm_yday:
            try:
                write_backup()
                last_day = now.tm_yday
            except Exception as exc:
                print(f"[ClearFin] backup failed: {type(exc).__name__}: {exc}", flush=True)
        time.sleep(600)


@app.route("/api/backup/marks", methods=["GET"])
def backup_marks_download():
    """The export as it is right now (also what the Mac keeps a daily copy of)."""
    return jsonify(export_marks())


@app.route("/api/backup/db", methods=["GET"])
def backup_db_download():
    """A consistent snapshot of the whole database."""
    BACKUP_DIR.mkdir(parents=True, exist_ok=True)
    snapshot = BACKUP_DIR / "segments-now.db"
    with get_db() as source:
        target = sqlite3.connect(str(snapshot))
        source.backup(target)
        target.close()
    return Response(snapshot.read_bytes(), mimetype="application/octet-stream")


@app.route("/api/backup/now", methods=["POST"])
def backup_now():
    export_path, db_path = write_backup()
    return jsonify({"export": export_path.name, "database": db_path.name})


@app.route("/api/admin/relink", methods=["POST"])
def admin_relink():
    """
    Re-attaches marks to movies by FILE PATH, for after Jellyfin hands out new
    IDs. Compares the newest backup with what Jellyfin has now; ?dry=0 applies
    it (default is a dry run that changes nothing). Administrator only.
    """
    if not require_admin():
        return jsonify({"error": "administrator only"}), 403
    apply = request.args.get("dry", "1") == "0"
    files = sorted(BACKUP_DIR.glob("marks-*.json"))
    if not files:
        return jsonify({"error": "no backup to relink from"}), 404
    data = json.loads(files[-1].read_text())

    r = requests.get(
        f"{JELLYFIN_URL}/Items", headers=jf_headers(), timeout=120,
        params={"Recursive": "true", "IncludeItemTypes": "Movie,Episode", "Fields": "Path", "Limit": "20000"},
    )
    r.raise_for_status()
    by_path = {it["Path"]: it["Id"] for it in r.json().get("Items", []) if it.get("Path")}
    current_ids = set(by_path.values())

    same, moved, lost = [], [], []
    for item in data["items"]:
        old_id, path = item["item_id"], item.get("path")
        if old_id in current_ids:
            same.append(old_id)
        elif path and path in by_path:
            moved.append((old_id, by_path[path], item.get("name")))
        else:
            lost.append({"item_id": old_id, "name": item.get("name"), "path": path})

    if apply and moved:
        with get_db() as conn:
            for old_id, new_id, _ in moved:
                for table in ("segments", "skip_offers", "segment_trash"):
                    conn.execute(f"UPDATE {table} SET item_id = ? WHERE item_id = ?", (new_id, old_id))
            conn.commit()
    return jsonify({
        "applied": apply, "backup": files[-1].name,
        "unchanged": len(same), "to_relink": len(moved), "cannot_find": lost,
        "relinked": [{"from": a, "to": b, "name": n} for a, b, n in moved],
    })


# ── "An Apple TV is watching…" notifications ──────────────────────────────────
#
# DECISION (2026-10): the server watches Jellyfin's list of active sessions
# and, when an Apple TV starts a movie or moves to another one, sends a push
# notification to the phone(s) registered by the Clearfin app. Real Apple push
# (APNs) needs a key from the developer account: drop the downloaded
# AuthKey_XXXXXXXXXX.p8 into /data/apns (the key id is in the file name) and
# it's picked up automatically. Until then notifications are logged only.

APNS_DIR = Path("/data/apns")
APNS_TEAM_ID = os.environ.get("APNS_TEAM_ID", "6N8WGEJ6TL")
APNS_TOPIC = os.environ.get("APNS_TOPIC", "com.crosswhite.clearfin")
# Sessions whose app name contains one of these count as "an Apple TV".
NOTIFY_CLIENTS = [c.strip().lower() for c in os.environ.get("CLEARFIN_NOTIFY_CLIENTS", "tvos").split(",") if c.strip()]
SESSION_POLL_SECONDS = 5
# A session has to be idle this long before the same movie counts as "started" again.
SESSION_FORGET_SECONDS = 90

_apns_lock = threading.Lock()
_apns_state = {"jwt": None, "jwt_made": 0.0, "client": None}
_push_log = collections.deque(maxlen=20)


def apns_key():
    """(key_id, private_key_pem) from the first AuthKey_*.p8 in /data/apns, or None."""
    try:
        for path in sorted(APNS_DIR.glob("AuthKey_*.p8")):
            return path.stem.replace("AuthKey_", ""), path.read_text()
    except OSError:
        pass
    return None


def _apns_jwt(key_id, pem):
    import jwt  # PyJWT

    now = time.time()
    with _apns_lock:
        # Apple wants a token refreshed between every 20 and 60 minutes.
        if _apns_state["jwt"] is None or now - _apns_state["jwt_made"] > 40 * 60:
            _apns_state["jwt"] = jwt.encode(
                {"iss": APNS_TEAM_ID, "iat": int(now)}, pem, algorithm="ES256", headers={"kid": key_id}
            )
            _apns_state["jwt_made"] = now
        return _apns_state["jwt"]


def _apns_client():
    import httpx

    with _apns_lock:
        if _apns_state["client"] is None:
            _apns_state["client"] = httpx.Client(http2=True, timeout=10)
        return _apns_state["client"]


def send_push(title, body):
    """Sends one notification to every registered phone. Returns how many accepted it."""
    key = apns_key()
    with get_db() as conn:
        devices = conn.execute("SELECT token, env FROM push_devices").fetchall()

    entry = {"time": time.time(), "title": title, "body": body, "devices": len(devices), "sent": 0, "note": ""}
    _push_log.appendleft(entry)
    print(f"[ClearFin] notify: {title} — {body} ({len(devices)} device(s))", flush=True)

    if key is None:
        entry["note"] = "no APNs key in /data/apns yet"
        return 0
    if not devices:
        entry["note"] = "no phone registered"
        return 0

    key_id, pem = key
    payload = {"aps": {"alert": {"title": title, "body": body}, "sound": "default", "thread-id": "clearfin-activity"}}
    sent = 0
    for device in devices:
        # The token only works against the environment the app was signed for;
        # try the remembered one first, then the other.
        order = ["sandbox", "production"] if device["env"] != "production" else ["production", "sandbox"]
        for env in order:
            host = "api.sandbox.push.apple.com" if env == "sandbox" else "api.push.apple.com"
            try:
                response = _apns_client().post(
                    f"https://{host}/3/device/{device['token']}",
                    json=payload,
                    headers={
                        "authorization": f"bearer {_apns_jwt(key_id, pem)}",
                        "apns-topic": APNS_TOPIC,
                        "apns-push-type": "alert",
                        "apns-priority": "10",
                    },
                )
            except Exception as exc:
                entry["note"] = f"{type(exc).__name__}: {exc}"[:200]
                break
            if response.status_code == 200:
                sent += 1
                if env != device["env"]:
                    with get_db() as conn:
                        conn.execute("UPDATE push_devices SET env = ? WHERE token = ?", (env, device["token"]))
                        conn.commit()
                break
            reason = ""
            try:
                reason = response.json().get("reason", "")
            except Exception:
                pass
            entry["note"] = f"{env}: {response.status_code} {reason}"[:200]
            if response.status_code == 410 or reason == "Unregistered":
                with get_db() as conn:
                    conn.execute("DELETE FROM push_devices WHERE token = ?", (device["token"],))
                    conn.commit()
                break
            if reason in ("BadDeviceToken", "DeviceTokenNotForTopic"):
                continue            # probably the other environment
            break
    entry["sent"] = sent
    return sent


def _watching_title(item):
    name = item.get("Name") or "something"
    if item.get("Type") == "Episode" and item.get("SeriesName"):
        season, number = item.get("ParentIndexNumber"), item.get("IndexNumber")
        tag = f" (S{season} E{number})" if season is not None and number is not None else ""
        return f"{item['SeriesName']}: {name}{tag}"
    return name


def _device_label(name, device_id=None):
    """"Master Bedroom Apple TV", from the name given on the web page when there is one."""
    if device_id:
        with get_db() as conn:
            row = conn.execute("SELECT name FROM device_names WHERE device_id = ?", (device_id,)).fetchone()
        if row:
            name = row["name"]
    name = (name or "").strip()
    # tvOS tells Jellyfin only "AppleTV"; that's no help, so call it what it is.
    if not name or name.lower().replace(" ", "") in ("appletv", "appletv4k"):
        return "An Apple TV"
    return name if "tv" in name.lower() else f"{name} Apple TV"


_session_seen = {}      # DeviceId -> {"item": id, "gone_since": time or None}
_session_primed = False


def check_sessions():
    """One look at Jellyfin: notify for any Apple TV that started or changed what it's watching."""
    global _session_primed
    r = requests.get(
        f"{JELLYFIN_URL}/Sessions", headers=jf_headers(), params={"ActiveWithinSeconds": 60}, timeout=8
    )
    r.raise_for_status()
    now = time.time()
    playing_now = set()

    for session in r.json():
        client = (session.get("Client") or "").lower()
        item = session.get("NowPlayingItem")
        if not item or not any(c in client for c in NOTIFY_CLIENTS):
            continue
        device = session.get("DeviceId") or session.get("Id")
        playing_now.add(device)
        seen = _session_seen.get(device)
        if seen is not None and seen["item"] == item.get("Id"):
            seen["gone_since"] = None
            continue
        _session_seen[device] = {"item": item.get("Id"), "gone_since": None}
        # The first look after a restart only learns what is already playing;
        # it must not announce a movie that started an hour ago.
        if _session_primed:
            send_push("Clearfin", f"{_device_label(session.get('DeviceName'), session.get('DeviceId'))} is watching {_watching_title(item)}")

    for device, seen in list(_session_seen.items()):
        if device in playing_now:
            continue
        seen["gone_since"] = seen["gone_since"] or now
        if now - seen["gone_since"] > SESSION_FORGET_SECONDS:
            del _session_seen[device]
    _session_primed = True


def _session_watcher():
    while True:
        try:
            check_sessions()
        except Exception as exc:
            print(f"[ClearFin] session check failed: {type(exc).__name__}: {exc}", flush=True)
        time.sleep(SESSION_POLL_SECONDS)


# ── Locking a device out of the app ───────────────────────────────────────────
#
# DECISION (2026-10): a parent can lock an Apple TV (or every device) from the
# iPhone. The apps ask this server whether they're locked every few seconds
# while open, and again each time they open, and cover themselves with a lock
# screen while the answer is yes. The apps remember the answer, so a TV that
# loses the connection stays locked rather than quietly unlocking.
#
# Reading the lock state needs nothing (the TVs ask without signing in).
# Changing it needs a Jellyfin administrator's token: the same login the
# parent's phone already has, so there is no new password to manage.

_admin_cache = {}       # token -> (checked_at, is_admin)


def require_admin():
    """True if the request carries a Jellyfin administrator's access token."""
    token = request.headers.get("X-Emby-Token", "").strip()
    if not token:
        return False
    now = time.time()
    cached = _admin_cache.get(token)
    if cached and now - cached[0] < 60:
        return cached[1]
    try:
        r = requests.get(f"{JELLYFIN_URL}/Users/Me", headers=jf_auth(token), timeout=8)
        is_admin = r.status_code == 200 and bool(r.json().get("Policy", {}).get("IsAdministrator"))
    except Exception:
        is_admin = False
    _admin_cache[token] = (now, is_admin)
    return is_admin


@app.route("/api/control/lock", methods=["GET"])
def control_lock_status():
    """What a device asks: am I locked, and what should the lock screen say?"""
    device = request.args.get("device", "")
    with get_db() as conn:
        rows = conn.execute(
            "SELECT device_id, locked, message FROM device_locks WHERE device_id IN (?, '*') AND locked = 1",
            (device,),
        ).fetchall()
    if not rows:
        return jsonify({"locked": False})
    # A lock set on this one device wins over the everyone-lock for the wording.
    row = next((r for r in rows if r["device_id"] == device), rows[0])
    return jsonify({"locked": True, "message": row["message"] or ""})


@app.route("/api/control/mode", methods=["POST"])
def control_mode_report():
    """The app says which version of a movie it started playing."""
    body = request.json or {}
    device, item = str(body.get("Device", "")).strip(), str(body.get("Item", "")).strip()
    mode = "filtered" if body.get("Mode") == "filtered" else "original"
    if not device or not item:
        return jsonify({"error": "missing device or item"}), 400
    with get_db() as conn:
        conn.execute(
            "INSERT INTO play_modes (device_id, item_id, mode, updated_at) VALUES (?, ?, ?, ?) "
            "ON CONFLICT(device_id, item_id) DO UPDATE SET mode = excluded.mode, updated_at = excluded.updated_at",
            (device, item, mode, time.time()),
        )
        conn.commit()
    return "", 204


@app.route("/api/control/stall", methods=["POST"])
def control_stall_report():
    """The app says playback froze for a while mid-movie."""
    body = request.json or {}
    device, item = str(body.get("Device", "")).strip(), str(body.get("Item", "")).strip()
    if not device or not item:
        return jsonify({"error": "missing device or item"}), 400
    try:
        position, seconds, ahead = (float(body.get(k) or 0) for k in ("Position", "Seconds", "Ahead"))
    except (TypeError, ValueError):
        return jsonify({"error": "bad numbers"}), 400
    with get_db() as conn:
        conn.execute(
            "INSERT INTO stall_log (device_id, item_id, at, position, seconds, ahead, mode, detail) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (device, item, time.time(), position, seconds, ahead, str(body.get("Mode", ""))[:30],
             str(body.get("Detail", ""))[:1500]),
        )
        conn.execute("DELETE FROM stall_log WHERE at < ?", (time.time() - 90 * 86400,))
        conn.commit()
    return "", 204


@app.route("/api/flags", methods=["POST"])
def flag_create():
    """The parent's phone flags the spot a TV is at, to come back to later."""
    if not require_admin():
        return jsonify({"error": "administrator only"}), 403
    body = request.json or {}
    item = str(body.get("Item", "")).strip()
    try:
        position = float(body.get("Position"))
    except (TypeError, ValueError):
        return jsonify({"error": "bad position"}), 400
    if not item or position < 0:
        return jsonify({"error": "missing item"}), 400
    flag_id, duplicate = _insert_flag(item, position, str(body.get("Device", ""))[:80], str(body.get("Note", ""))[:300])
    return jsonify({"id": flag_id, "duplicate": duplicate})


def _insert_flag(item, position, device, note=""):
    """Adds a flag unless the same moment is already flagged. Returns (id, duplicate)."""
    with get_db() as conn:
        # Tapping twice for the same moment is one flag, not two.
        same = conn.execute(
            "SELECT id FROM flags WHERE item_id = ? AND resolved_at IS NULL AND ABS(position - ?) < 8",
            (item, position),
        ).fetchone()
        if same:
            return same["id"], True
        cur = conn.execute(
            "INSERT INTO flags (item_id, position, device_id, created_at, note) VALUES (?, ?, ?, ?, ?)",
            (item, position, device, time.time(), note),
        )
        conn.commit()
        return cur.lastrowid, False


def _parse_jellyfin_time(text):
    """Jellyfin's timestamps carry 7 fractional digits, which Python won't read."""
    try:
        text = re.sub(r"(\.\d{6})\d+", r"\1", text or "")
        return datetime.datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None


@app.route("/api/flags/now", methods=["POST"])
def flag_now():
    """
    Flags whatever is playing right now, wherever it is. For the phone's Lock
    Screen / Action button: the phone needn't know what is playing or how far
    in, it just says "now". The worst anyone else on the network can do with
    this is add an entry to the parent's list.
    """
    try:
        r = requests.get(f"{JELLYFIN_URL}/Sessions", headers=jf_headers(), params={"activeWithinSeconds": 120}, timeout=8)
        r.raise_for_status()
        sessions = r.json()
    except Exception:
        return jsonify({"error": "can't reach Jellyfin"}), 502

    flagged = []
    for session in sessions:
        item = session.get("NowPlayingItem")
        if not item or not item.get("Id"):
            continue
        state = session.get("PlayState") or {}
        position = (state.get("PositionTicks") or 0) / 1e7
        if not state.get("IsPaused"):
            # The TV reports every few seconds; carry the position forward from the last report.
            checked = _parse_jellyfin_time(session.get("LastPlaybackCheckIn")) or _parse_jellyfin_time(session.get("LastActivityDate"))
            if checked:
                position += min(max(time.time() - checked, 0), 30)
        _id, duplicate = _insert_flag(item["Id"], position, str(session.get("DeviceId", ""))[:80])
        name = item.get("Name") or "Unknown"
        if item.get("SeriesName"):
            name = f'{item["SeriesName"]}: {name}'
        flagged.append({"id": _id, "name": name, "position": position, "duplicate": duplicate})
    return jsonify({"flagged": flagged})


@app.route("/api/flags", methods=["GET"])
def flag_list():
    """Flags still waiting for attention, oldest first, with movie and room names."""
    with get_db() as conn:
        rows = [dict(r) for r in conn.execute(
            "SELECT * FROM flags WHERE resolved_at IS NULL ORDER BY created_at")]
        names = {r["device_id"]: r["name"] for r in conn.execute("SELECT * FROM device_names")}
    try:
        details = _item_details({r["item_id"] for r in rows})
    except Exception:
        details = {}
    for r in rows:
        info = details.get(r["item_id"]) or {}
        r["name"] = info.get("name") or r["item_id"]
        if info.get("series"):  # an episode: say which show and episode
            r["name"] = f'{info["series"]} S{info.get("season") or 0} E{info.get("episode") or 0} · {r["name"]}'
        r["year"] = info.get("year")
        r["runtime_ticks"] = info.get("runtime_ticks") or 0
        r["room"] = names.get(r["device_id"]) or ""
    return jsonify({"items": rows})


@app.route("/api/flags/<int:flag_id>", methods=["DELETE"])
def flag_resolve(flag_id):
    """Marks a flag as dealt with (kept in the table, no longer listed)."""
    with get_db() as conn:
        conn.execute("UPDATE flags SET resolved_at = ? WHERE id = ?", (time.time(), flag_id))
        conn.commit()
    return "", 204


@app.route("/api/control/stalls", methods=["GET"])
def control_stalls():
    """Recent playback stalls, newest first, with room and movie names."""
    days = min(90, max(1, int(request.args.get("days", 14))))
    with get_db() as conn:
        rows = [dict(r) for r in conn.execute(
            "SELECT * FROM stall_log WHERE at >= ? ORDER BY at DESC LIMIT 200", (time.time() - days * 86400,))]
        names = {r["device_id"]: r["name"] for r in conn.execute("SELECT * FROM device_names")}
    try:
        details = _item_details({r["item_id"] for r in rows})
    except Exception:
        details = {}
    for r in rows:
        r["room"] = names.get(r["device_id"]) or "Unnamed device"
        r["name"] = (details.get(r["item_id"]) or {}).get("name") or r["item_id"]
    return jsonify({"items": rows})


@app.route("/api/control/timeline", methods=["GET"])
def control_timeline():
    """
    For the parent's screen: which version a device is playing and which stretches
    of the original that version leaves out, so the playhead can be shown in the
    time of the file actually playing. Times are in seconds of the original.
    """
    if not require_admin():
        return jsonify({"error": "administrator only"}), 403
    device, item = request.args.get("device", ""), request.args.get("item", "")
    with get_db() as conn:
        row = conn.execute(
            "SELECT mode FROM play_modes WHERE device_id = ? AND item_id = ?", (device, item)
        ).fetchone()
    mode = row["mode"] if row else "unknown"
    removed = []
    if mode == "filtered":
        try:
            _, duration = jellyfin_item_info(item)
            removed = [[a, b] for a, b in _skip_ranges(get_item_segments(item), duration)]
        except Exception:
            removed = []
    return jsonify({"Mode": mode, "Removed": removed})


@app.route("/api/control/locks", methods=["GET"])
def control_lock_list():
    if not require_admin():
        return jsonify({"error": "administrator only"}), 403
    with get_db() as conn:
        rows = conn.execute("SELECT device_id, message FROM device_locks WHERE locked = 1").fetchall()
    return jsonify({"Items": [{"Id": r["device_id"], "Message": r["message"] or ""} for r in rows]})


@app.route("/api/control/lock", methods=["PUT"])
def control_lock_set():
    if not require_admin():
        return jsonify({"error": "administrator only"}), 403
    body = request.json or {}
    device = str(body.get("Id", "")).strip()
    if not device:
        return jsonify({"error": "no device"}), 400
    locked = 1 if body.get("Locked") else 0
    message = str(body.get("Message", "")).strip()[:300]
    with get_db() as conn:
        conn.execute(
            "INSERT INTO device_locks (device_id, locked, message, updated_at) VALUES (?, ?, ?, ?) "
            "ON CONFLICT(device_id) DO UPDATE SET locked = excluded.locked, message = excluded.message, updated_at = excluded.updated_at",
            (device, locked, message, time.time()),
        )
        conn.commit()
    print(f"[ClearFin] {'LOCKED' if locked else 'unlocked'} {device}: {message}", flush=True)
    return "", 204


@app.route("/api/storage", methods=["GET"])
def storage_overview():
    """Free space on the media drive, and the files Clearfin keeps on it that can be removed."""
    usage = shutil.disk_usage(FILTERED_DIR)
    with get_db() as conn:
        used = {r["filename"]: r["last_used"] for r in conn.execute("SELECT filename, last_used FROM filtered_use")}

    reviews, copies = [], []
    for p in sorted(PREVIEW_DIR.glob("*-preview.mp4")):
        reviews.append({"item_id": p.name.split("-")[0], "size": p.stat().st_size,
                        "last_played": used.get(f"previews/{p.name}", p.stat().st_mtime)})
    for p in sorted(FILTERED_DIR.glob("*.mp4")):
        m = FILTERED_NAME_RE.match(p.name)
        if m:
            copies.append({"item_id": m.group(1), "size": p.stat().st_size,
                           "clears_at": used.get(p.name, p.stat().st_mtime) + UNUSED_LIMIT_SECONDS,
                           "current": p.name == current_filtered_name(m.group(1))})
    try:
        details = _item_details({e["item_id"] for e in reviews + copies})
    except Exception:
        details = {}
    for e in reviews + copies:
        e["name"] = (details.get(e["item_id"]) or {}).get("name") or e["item_id"]
    return jsonify({"free": usage.free, "total": usage.total, "reviews": reviews, "copies": copies})


def _now_playing_ids():
    """Item IDs being played right now, according to Jellyfin."""
    r = requests.get(f"{JELLYFIN_URL}/Sessions", headers=jf_headers(), timeout=10)
    r.raise_for_status()
    return {s["NowPlayingItem"]["Id"] for s in r.json() if s.get("NowPlayingItem")}


@app.route("/api/filtered-copy/<item_id>", methods=["DELETE"])
def delete_filtered_copy(item_id):
    """
    Removes a movie's built filtered copy to free the space. Marks are kept; the
    copy is built again the next time the movie is played with filtering.
    """
    paths = [p for p in FILTERED_DIR.glob("*.mp4")
             if (m := FILTERED_NAME_RE.match(p.name)) and m.group(1) == item_id]
    if not paths:
        return jsonify({"error": "There is no filtered copy of this movie."}), 404
    try:
        playing = item_id in _now_playing_ids()
    except Exception:
        return jsonify({"error": "Couldn't check whether it's being watched, so nothing was deleted."}), 502
    if playing:
        return jsonify({"error": "Someone is watching this movie. Try again when it's over."}), 409
    freed = 0
    with get_db() as conn:
        for p in paths:
            freed += p.stat().st_size
            p.unlink(missing_ok=True)
            conn.execute("DELETE FROM filtered_use WHERE filename = ?", (p.name,))
        conn.commit()
    return jsonify({"freed": freed})


@app.route("/api/devices", methods=["GET"])
def devices_list():
    """The Apple TVs Jellyfin has seen lately, with the names given to them."""
    try:
        r = requests.get(f"{JELLYFIN_URL}/Devices", headers=jf_headers(), timeout=10)
        r.raise_for_status()
        items = r.json().get("Items", [])
    except Exception as exc:
        return jsonify({"error": str(exc)}), 502
    cutoff = time.time() - 21 * 86400
    with get_db() as conn:
        names = {row["device_id"]: row["name"] for row in conn.execute("SELECT * FROM device_names")}
    out = []
    for d in items:
        if not any(c in (d.get("AppName") or "").lower() for c in NOTIFY_CLIENTS):
            continue
        try:
            last = datetime.datetime.fromisoformat((d.get("DateLastActivity") or "")[:19]).replace(tzinfo=datetime.timezone.utc).timestamp()
        except ValueError:
            continue
        if last < cutoff:
            continue
        out.append({"Id": d["Id"], "LastUser": d.get("LastUserName"), "LastActivity": last, "Name": names.get(d["Id"], "")})
    # Jellyfin lists a device once per profile that used it; keep the latest of each.
    newest = {}
    for entry in sorted(out, key=lambda x: x["LastActivity"]):
        newest[entry["Id"]] = entry
    out = list(newest.values())
    out.sort(key=lambda x: -x["LastActivity"])
    return jsonify({"Items": out})


@app.route("/api/devices/name", methods=["POST"])
def devices_name():
    body = request.json or {}
    device_id, name = str(body.get("Id", "")).strip(), str(body.get("Name", "")).strip()[:40]
    if not device_id:
        return jsonify({"error": "no device"}), 400
    with get_db() as conn:
        if name:
            conn.execute("INSERT INTO device_names (device_id, name) VALUES (?, ?) ON CONFLICT(device_id) DO UPDATE SET name = excluded.name", (device_id, name))
        else:
            conn.execute("DELETE FROM device_names WHERE device_id = ?", (device_id,))
        conn.commit()
    return "", 204


@app.route("/api/push/register", methods=["POST"])
def push_register():
    body = request.json or {}
    token = str(body.get("token", "")).strip().lower()
    if not re.fullmatch(r"[0-9a-f]{32,200}", token):
        return jsonify({"error": "bad token"}), 400
    env = "production" if body.get("env") == "production" else "sandbox"
    now = time.time()
    with get_db() as conn:
        conn.execute(
            "INSERT INTO push_devices (token, env, created_at, last_seen) VALUES (?, ?, ?, ?) "
            "ON CONFLICT(token) DO UPDATE SET env = excluded.env, last_seen = excluded.last_seen",
            (token, env, now, now),
        )
        conn.commit()
    return "", 204


@app.route("/api/push/unregister", methods=["POST"])
def push_unregister():
    token = str((request.json or {}).get("token", "")).strip().lower()
    with get_db() as conn:
        conn.execute("DELETE FROM push_devices WHERE token = ?", (token,))
        conn.commit()
    return "", 204


@app.route("/api/push/status", methods=["GET"])
def push_status():
    key = apns_key()
    with get_db() as conn:
        devices = conn.execute("SELECT count(*) FROM push_devices").fetchone()[0]
    return jsonify({
        "key_present": key is not None,
        "key_id": key[0] if key else None,
        "devices": devices,
        "watching": [c for c in NOTIFY_CLIENTS],
        "recent": list(_push_log),
    })


@app.route("/api/push/test", methods=["POST"])
def push_test():
    sent = send_push("Clearfin", "Test notification — this is how Apple TV activity will look.")
    return jsonify({"sent": sent, "recent": list(_push_log)[:1]})


@app.route("/api/segments-summary", methods=["GET"])
def segments_summary():
    """Item IDs that have at least one segment.

    The episode list marks which episodes have already been reviewed. Asking
    /api/segments/<id> once per episode would be 155 requests for Bluey alone,
    all hitting the Pi at once for a decoration. One DISTINCT does it.

    Deliberately NOT /api/segments/summary: that would sit under the same
    prefix as /api/segments/<item_id>, and while Werkzeug happens to prefer
    the static rule, relying on that is a trap for whoever reads it next.
    """
    with get_db() as conn:
        rows = conn.execute("SELECT DISTINCT item_id FROM segments WHERE enabled = 1").fetchall()
    return jsonify({"ItemIds": [row["item_id"] for row in rows]})


@app.route("/api/segments", methods=["POST"])
def create_segment():
    body = request.json
    seg_id = str(uuid.uuid4())
    with get_db() as conn:
        conn.execute(
            "INSERT INTO segments (id, item_id, type, start_ticks, end_ticks) "
            "VALUES (?, ?, ?, ?, ?)",
            (
                seg_id,
                body["ItemId"],
                body["Type"],
                body["StartTicks"],
                body["EndTicks"],
            ),
        )
        conn.commit()
    return jsonify({"Id": seg_id}), 201


@app.route("/api/segments/<segment_id>", methods=["PUT"])
def update_segment(segment_id):
    """
    Edits an existing segment in place.

    Timecodes are usually typed a second or two off and need nudging, which
    previously meant deleting the row and retyping the whole thing. Note the
    filtered copy on disk is keyed by a hash of the segment list (see
    segments_cache_key), so changing a segment here automatically orphans the
    old filtered file and causes the next /api/prepare to rebuild it.
    """
    body = request.json or {}

    with get_db() as conn:
        existing = conn.execute(
            "SELECT id FROM segments WHERE id = ?", (segment_id,)
        ).fetchone()

        if existing is None:
            return jsonify({"error": "segment not found"}), 404

        conn.execute(
            "UPDATE segments SET type = ?, start_ticks = ?, end_ticks = ? WHERE id = ?",
            (
                body["Type"],
                body["StartTicks"],
                body["EndTicks"],
                segment_id,
            ),
        )
        conn.commit()

    return jsonify({"Id": segment_id}), 200


@app.route("/api/segments/<segment_id>", methods=["DELETE"])
def delete_segment(segment_id):
    with get_db() as conn:
        row = conn.execute("SELECT * FROM segments WHERE id = ?", (segment_id,)).fetchone()
        if row is not None:
            # Kept for TRASH_KEEP_SECONDS so an accidental delete can be undone.
            conn.execute(
                "INSERT INTO segment_trash (trash_id, item_id, row_json, deleted_at) VALUES (?, ?, ?, ?)",
                (str(uuid.uuid4()), row["item_id"], json.dumps(dict(row)), time.time()),
            )
        conn.execute("DELETE FROM segments WHERE id = ?", (segment_id,))
        conn.commit()
    return "", 204


@app.route("/api/preview/<item_id>/status", methods=["GET"])
def preview_status(item_id):
    """
    Reports whether this item can be reviewed in the browser yet.

    States:
      direct   — source is already browser-playable, stream it as-is
      ready    — a remuxed preview exists on disk
      building — a remux is running; poll again
      none     — nothing built yet, POST to /api/preview/<id> to start
      error    — the last attempt failed, with a reason
    """
    try:
        local_path, _ = jellyfin_item_info(item_id)
    except Exception as e:
        return jsonify({"state": "error", "error": str(e)}), 200

    if not os.path.exists(local_path):
        return jsonify({"state": "error", "error": "source file not found on the server"}), 200

    if preview_path(item_id).exists():
        try:
            size = preview_path(item_id).stat().st_size
        except OSError:
            size = 0
        return jsonify({"state": "ready", "size": size})

    state = get_preview_state(item_id)

    if state == "building":
        return jsonify({"state": "building"})

    if state and state.startswith("error:"):
        return jsonify({"state": "error", "error": state[len("error:"):].strip()})

    try:
        if is_browser_playable(local_path):
            return jsonify({"state": "direct"})
    except Exception as e:
        return jsonify({"state": "error", "error": f"couldn't inspect the file ({e})"}), 200

    return jsonify({"state": "none"})


@app.route("/api/preview/<item_id>", methods=["POST"])
def start_preview(item_id):
    """
    Kicks off a background remux. Returns immediately — a full movie takes
    a minute or two, far too long to hold an HTTP request (or a browser's
    patience) open for.
    """
    if preview_path(item_id).exists():
        return jsonify({"state": "ready"})

    if get_preview_state(item_id) == "building":
        return jsonify({"state": "building"})

    try:
        local_path, _ = jellyfin_item_info(item_id)
    except Exception as e:
        return jsonify({"state": "error", "error": str(e)}), 200

    if not os.path.exists(local_path):
        return jsonify({"state": "error", "error": "source file not found on the server"}), 200

    _set_preview_state(item_id, "building")

    def worker():
        try:
            build_preview_file(item_id, local_path)
        except subprocess.TimeoutExpired:
            _set_preview_state(item_id, "error: the remux took too long and was stopped")
        except subprocess.CalledProcessError as e:
            detail = (e.stderr or b"").decode("utf-8", "replace").strip().splitlines()
            reason = detail[-1] if detail else "ffmpeg failed"
            _set_preview_state(item_id, f"error: {reason}")
        except Exception as e:
            _set_preview_state(item_id, f"error: {e}")

    threading.Thread(target=worker, daemon=True).start()

    return jsonify({"state": "building"})


@app.route("/api/preview/<item_id>", methods=["DELETE"])
def delete_preview(item_id):
    """
    "Done reviewing": removes this movie's review file. It is only a
    browser-friendly copy for the review player — never used by the Apple TV
    or iPhone — and is rebuilt if the movie is ever reviewed again.
    """
    if get_preview_state(item_id) == "building":
        return jsonify({"error": "still being prepared"}), 409
    path = preview_path(item_id)
    freed = 0
    if path.exists():
        freed = path.stat().st_size
        path.unlink()
    with get_db() as conn:
        conn.execute("DELETE FROM filtered_use WHERE filename = ?", (f"previews/{path.name}",))
        conn.commit()
    with _preview_state_guard:
        _preview_state.pop(item_id, None)
    if freed:
        with open(CLEANUP_LOG, "a") as f:
            f.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} removed review file {path.name} ({freed / 1e9:.1f} GB): done reviewing\n")
    return jsonify({"freed": freed})


@app.route("/api/stream/<item_id>", methods=["GET"])
def stream(item_id):
    """
    Serves video for in-browser review while marking timecodes.

    Prefers a remuxed preview when one exists, otherwise falls back to the
    original if it's already browser-playable. Serving straight off disk
    (rather than proxying Jellyfin) means `conditional=True` gives real HTTP
    range support, so seeking is instant instead of pulling the whole movie —
    which is the entire point when hunting for an exact moment.
    """
    preview = preview_path(item_id)

    if preview.exists():
        touch_filtered(f"previews/{preview.name}")
        return send_file(str(preview), mimetype="video/mp4", conditional=True)

    try:
        local_path, _ = jellyfin_item_info(item_id)
    except Exception as e:
        return jsonify({"error": str(e)}), 502

    if not os.path.exists(local_path):
        return jsonify({"error": f"source not found: {local_path}"}), 404

    ext = Path(local_path).suffix.lower()
    mimetype = {
        ".mp4": "video/mp4",
        ".m4v": "video/mp4",
        ".mkv": "video/x-matroska",
        ".webm": "video/webm",
        ".mov": "video/quicktime",
        ".avi": "video/x-msvideo",
    }.get(ext, "application/octet-stream")

    return send_file(local_path, mimetype=mimetype, conditional=True)


@app.route("/api/prepare/<item_id>", methods=["GET"])
def prepare(item_id):
    """
    Ensures a ClearFin-filtered copy of this item exists (segments edited out
    server-side via ffmpeg stream copy). Blocking — remuxing is fast since no
    re-encode of video happens. Returns a URL the client can play directly.
    """
    segments = get_item_segments(item_id)
    if not segments:
        return jsonify({"filtered": False})

    try:
        local_path, duration = jellyfin_item_info(item_id)
        if not os.path.exists(local_path):
            return jsonify({"filtered": False, "error": f"source not found: {local_path}"}), 200
        out_path = build_filtered_file(item_id, local_path, duration, segments)
    except Exception as e:
        return jsonify({"filtered": False, "error": str(e)}), 200

    touch_filtered(out_path.name)
    return jsonify({"filtered": True, "url": f"/api/filtered/{out_path.name}"})


@app.route("/api/prepare/<item_id>/progress", methods=["GET"])
def prepare_progress(item_id):
    """
    Reports how far along a filtered build is, so a waiting client can show a
    real progress bar rather than an indefinite spinner.

    Polled alongside the blocking /api/prepare call, not instead of it — this
    is purely informational and never drives the playback decision.
    """
    progress = get_build_progress(item_id)

    if progress is None:
        return jsonify({"building": False})

    return jsonify({
        "building": True,
        "percent": progress["percent"],
        "label": progress["label"],
    })


@app.route("/api/filtered/<filename>", methods=["GET"])
def filtered(filename):
    path = FILTERED_DIR / filename
    if not path.exists():
        return "", 404
    touch_filtered(filename)
    return send_file(str(path), mimetype="video/mp4", conditional=True)


# ── Filtered copies: status, build on demand, automatic cleanup ──────────────
#
# A "filtered copy" is the edited movie file built from a movie's marks. The
# marks themselves (segments) are never touched by anything in this section —
# only the built files, which can always be rebuilt from the marks.

FILTERED_NAME_RE = re.compile(r"^([0-9a-f]{32})-([0-9a-f]{16})\.mp4$")

# A copy not played, downloaded or built for this long is deleted.
UNUSED_LIMIT_SECONDS = 48 * 3600
# Review files (browser previews) are a safety net behind the "Done reviewing"
# button: any not played for this long are removed.
PREVIEW_UNUSED_LIMIT_SECONDS = 7 * 24 * 3600
# An out-of-date copy (superseded by newer edits) is deleted once nobody has
# touched it for this long, so one that is mid-play is never pulled away.
STALE_GRACE_SECONDS = 2 * 3600
CLEANUP_INTERVAL_SECONDS = 1800
CLEANUP_LOG = Path("/data/cleanup.log")

_use_written: dict[str, float] = {}
_use_written_guard = threading.Lock()


def touch_filtered(filename):
    """Records that this copy was just built or used. Throttled: a playing
    movie fetches hundreds of ranges a minute."""
    now = time.time()
    with _use_written_guard:
        if now - _use_written.get(filename, 0) < 60:
            return
        _use_written[filename] = now
    with get_db() as conn:
        conn.execute(
            "INSERT INTO filtered_use (filename, last_used) VALUES (?, ?) "
            # MAX: a copy being kept for later (last_used set ahead of now, see
            # keep_copy) must not have its hold cut short by someone playing it.
            "ON CONFLICT(filename) DO UPDATE SET last_used = MAX(filtered_use.last_used, excluded.last_used)",
            (filename, now),
        )
        conn.commit()


def current_filtered_name(item_id):
    """The filename a copy built from the movie's *current* edits would have."""
    segments = get_item_segments(item_id)
    if not segments:
        return None
    return f"{item_id}-{segments_cache_key(segments)}.mp4"


_build_queue: "queue.Queue[str]" = queue.Queue()
_build_queued: set[str] = set()
_build_errors: dict[str, str] = {}
_build_guard = threading.Lock()


def _build_worker():
    """Builds queued movies one at a time, so queuing several for movie night
    doesn't have them all fighting over the Pi's processor and disk."""
    while True:
        item_id = _build_queue.get()
        try:
            segments = get_item_segments(item_id)
            if segments:
                local_path, duration = jellyfin_item_info(item_id)
                out_path = build_filtered_file(item_id, local_path, duration, segments)
                touch_filtered(out_path.name)
            with _build_guard:
                _build_errors.pop(item_id, None)
        except Exception as exc:
            print(f"[ClearFin] queued build failed for {item_id}: {exc}", flush=True)
            with _build_guard:
                _build_errors[item_id] = str(exc)[:300]
        finally:
            with _build_guard:
                _build_queued.discard(item_id)


@app.route("/api/filtered-status/<item_id>", methods=["GET"])
def filtered_status(item_id):
    """ready | outdated | none | building | queued | no_edits | error"""
    name = current_filtered_name(item_id)
    if name is None:
        return jsonify({"state": "no_edits"})

    progress = get_build_progress(item_id)
    if progress is not None:
        return jsonify({"state": "building", "percent": progress["percent"], "label": progress["label"]})
    with _build_guard:
        if item_id in _build_queued:
            return jsonify({"state": "queued"})
        error = _build_errors.get(item_id)

    path = FILTERED_DIR / name
    if path.exists():
        st = path.stat()
        with get_db() as conn:
            row = conn.execute("SELECT last_used FROM filtered_use WHERE filename = ?", (name,)).fetchone()
        last_used = row["last_used"] if row else st.st_mtime
        return jsonify({
            "state": "ready", "url": f"/api/filtered/{name}", "size": st.st_size, "built_at": st.st_mtime,
            # When the automatic cleanup would remove it if nobody plays it before then.
            "clears_at": last_used + UNUSED_LIMIT_SECONDS,
        })
    if error:
        return jsonify({"state": "error", "error": error})
    others = [p for p in FILTERED_DIR.glob(f"{item_id}-*.mp4") if FILTERED_NAME_RE.match(p.name)]
    return jsonify({"state": "outdated" if others else "none"})


@app.route("/api/keep/<item_id>", methods=["POST"])
def keep_copy(item_id):
    """
    Holds the movie's built copy for `days` more days (default 4) from now, so
    the 48-hour cleanup doesn't remove it between viewings of a movie that is
    taking a few evenings. Playing it never shortens the hold.
    """
    days = min(max(float((request.get_json(silent=True) or {}).get("days", 4)), 0.5), 30)
    name = current_filtered_name(item_id)
    if name is None or not (FILTERED_DIR / name).exists():
        return jsonify({"error": "There is no built copy to keep."}), 404
    until = time.time() + days * 86400
    with get_db() as conn:
        # The cleanup compares idle time with the 48-hour limit, so setting
        # "last used" ahead of now is how a longer hold is expressed.
        conn.execute(
            "INSERT INTO filtered_use (filename, last_used) VALUES (?, ?) "
            "ON CONFLICT(filename) DO UPDATE SET last_used = MAX(filtered_use.last_used, excluded.last_used)",
            (name, until - UNUSED_LIMIT_SECONDS),
        )
        conn.commit()
    return jsonify({"keeps_until": until})


@app.route("/api/build/<item_id>", methods=["POST"])
def build_now(item_id):
    """Queues a filtered copy to be built now, ahead of anyone playing it."""
    name = current_filtered_name(item_id)
    if name is None:
        return jsonify({"state": "no_edits"})
    if (FILTERED_DIR / name).exists():
        return jsonify({"state": "ready"})
    with _build_guard:
        if item_id in _build_queued or get_build_progress(item_id) is not None:
            return jsonify({"state": "queued"})
        _build_errors.pop(item_id, None)
        _build_queued.add(item_id)
    _build_queue.put(item_id)
    return jsonify({"state": "queued"}), 202


def plan_cleanup(now=None):
    """Which filtered copies should be deleted right now, and why."""
    now = now or time.time()
    with get_db() as conn:
        used = {r["filename"]: r["last_used"] for r in conn.execute("SELECT filename, last_used FROM filtered_use")}

    by_item = collections.defaultdict(list)
    for p in FILTERED_DIR.glob("*.mp4"):
        m = FILTERED_NAME_RE.match(p.name)
        if m:
            by_item[m.group(1)].append(p)

    doomed = []
    for item_id, paths in by_item.items():
        if get_build_progress(item_id) is not None:
            continue   # never delete while this movie is being built
        with _build_guard:
            if item_id in _build_queued:
                continue
        current = current_filtered_name(item_id)
        for p in paths:
            try:
                size = p.stat().st_size
                idle = now - used.get(p.name, p.stat().st_mtime)
            except OSError:
                continue
            if p.name != current:
                if idle > STALE_GRACE_SECONDS:
                    doomed.append((p, size, "out of date: newer edits exist" if current else "no active edits any more"))
            elif idle > UNUSED_LIMIT_SECONDS:
                doomed.append((p, size, f"not used for {int(idle // 3600)} hours"))

    # Review files
    for p in PREVIEW_DIR.glob("*-preview.mp4"):
        item_id = p.name.split("-")[0]
        if get_preview_state(item_id) == "building":
            continue
        try:
            size = p.stat().st_size
            idle = now - used.get(f"previews/{p.name}", p.stat().st_mtime)
        except OSError:
            continue
        if idle > PREVIEW_UNUSED_LIMIT_SECONDS:
            doomed.append((p, size, f"review file not played for {int(idle // 86400)} days"))
    return doomed


def run_cleanup(dry=False):
    freed = 0
    for p, size, reason in plan_cleanup():
        line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {'WOULD DELETE' if dry else 'deleted'} {p.name} ({size / 1e9:.1f} GB): {reason}"
        print("[ClearFin] cleanup:", line, flush=True)
        if dry:
            continue
        try:
            p.unlink()
            freed += size
            key = f"previews/{p.name}" if p.parent == PREVIEW_DIR else p.name
            with get_db() as conn:
                conn.execute("DELETE FROM filtered_use WHERE filename = ?", (key,))
                conn.commit()
            with open(CLEANUP_LOG, "a") as f:
                f.write(line + "\n")
        except OSError as exc:
            print(f"[ClearFin] cleanup could not delete {p.name}: {exc}", flush=True)
    return freed


@app.route("/api/cleanup", methods=["GET"])
def cleanup_preview():
    """What the automatic cleanup would delete right now. Deletes nothing."""
    return jsonify([
        {"file": p.name, "gigabytes": round(size / 1e9, 1), "reason": reason}
        for p, size, reason in plan_cleanup()
    ])


def _cleanup_loop():
    time.sleep(120)
    while True:
        try:
            run_cleanup()
        except Exception as exc:
            print(f"[ClearFin] cleanup error: {exc}", flush=True)
        time.sleep(CLEANUP_INTERVAL_SECONDS)


def start_background_threads():
    threading.Thread(target=_build_worker, daemon=True).start()
    threading.Thread(target=_cleanup_loop, daemon=True).start()
    threading.Thread(target=_session_watcher, daemon=True).start()
    threading.Thread(target=_backup_loop, daemon=True).start()
    home_videos_page.start()


if __name__ == "__main__":
    start_background_threads()
    app.run(host="0.0.0.0", port=8099)
