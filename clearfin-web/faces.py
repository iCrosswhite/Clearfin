"""
Who is in the home videos.

A background scan samples frames from each video and asks Immich's face model
(on the same NAS, nothing leaves the house) for the faces in them. Each person
seen in a video becomes one "appearance". The web page groups appearances that
look alike; you name a group and untick the wrong ones, and only those checked
appearances count as that person. A collection can then be made from them.
"""

import json
import os
import subprocess
import tempfile
import threading
import time
from pathlib import Path

import numpy as np
import requests
from flask import Response, jsonify, request, send_file

ML_URL = os.environ.get("IMMICH_ML_URL", "http://immich_machine_learning:3003").rstrip("/")
CROPS = Path("/data/faces")

MODEL = {"facial-recognition": {
    "detection": {"modelName": "buffalo_l", "options": {"minScore": 0.7}},
    "recognition": {"modelName": "buffalo_l"},
}}
MIN_FACE_PIXELS = 50          # in a frame 1280 wide; smaller ones are guesswork
SAME_IN_VIDEO = 0.5           # cosine similarity to count as the same person
SAME_ACROSS_VIDEOS = 0.45
SECONDS_BETWEEN_FRAMES = 2
MAX_FRAMES = 2400


def register(bp, *, get_db, jf, library_videos, same_clip, is_special, hidden_tag, collections, make_collection,
             rename_collection, fail):
    with get_db() as conn:
        conn.execute("CREATE TABLE IF NOT EXISTS face_settings (key TEXT PRIMARY KEY, value TEXT)")
        conn.execute("CREATE TABLE IF NOT EXISTS face_people (id INTEGER PRIMARY KEY, name TEXT UNIQUE COLLATE NOCASE)")
        conn.execute("""CREATE TABLE IF NOT EXISTS face_scans (
            video_id TEXT PRIMARY KEY, error TEXT, scanned_at REAL NOT NULL)""")
        conn.execute("""CREATE TABLE IF NOT EXISTS faces (
            id INTEGER PRIMARY KEY, video_id TEXT NOT NULL, seen INTEGER NOT NULL, embedding BLOB NOT NULL,
            person_id INTEGER, rejected TEXT NOT NULL DEFAULT '', ignored INTEGER NOT NULL DEFAULT 0)""")
        conn.commit()
    CROPS.mkdir(parents=True, exist_ok=True)
    state = {"current": None, "paused": False}

    def rows(sql, args=()):
        with get_db() as conn:
            return [dict(r) for r in conn.execute(sql, args)]

    def run(sql, args=()):
        with get_db() as conn:
            cursor = conn.execute(sql, args)
            conn.commit()
            return cursor.lastrowid

    def enabled():
        return bool(rows("SELECT 1 FROM face_settings WHERE key = 'scan' AND value = 'on'"))

    def scannable():
        """One of each clip, leaving out hidden and Special ones."""
        clips = {}
        for v in library_videos():
            clips.setdefault(same_clip(v), []).append(v)
        return [copies[0] for copies in clips.values()
                if not any(is_special(c) or hidden_tag in (c.get("Tags") or []) for c in copies)]

    # ── Scanning ──────────────────────────────────────────────────────────

    def someone_is_watching():
        try:
            return any(s.get("NowPlayingItem") for s in jf("GET", "/Sessions", params={"activeWithinSeconds": 120}))
        except Exception:
            return False

    def wait_while_watching():
        while someone_is_watching():
            state["paused"] = True
            time.sleep(60)
        state["paused"] = False

    def find_faces(frame):
        with open(frame, "rb") as image:
            r = requests.post(f"{ML_URL}/predict", data={"entries": json.dumps(MODEL)},
                              files={"image": image}, timeout=120)
        r.raise_for_status()
        for face in r.json().get("facial-recognition", []):
            box = face["boundingBox"]
            if box["x2"] - box["x1"] < MIN_FACE_PIXELS:
                continue
            vector = face["embedding"]
            vector = np.array(json.loads(vector) if isinstance(vector, str) else vector, dtype=np.float32)
            yield vector / np.linalg.norm(vector), box, face["score"]

    def scan(video):
        path = video["Path"].replace("/data", "/media", 1)
        seconds = (video.get("RunTimeTicks") or 0) / 10_000_000
        step = SECONDS_BETWEEN_FRAMES if seconds > 30 else 0.5
        people = []
        with tempfile.TemporaryDirectory() as folder:
            # Long videos decode only keyframes, which is many times faster.
            quick = ["-skip_frame", "nokey"] if seconds > 120 else []
            subprocess.run(
                ["nice", "-n", "15", "ffmpeg", "-v", "error", "-nostdin", *quick, "-i", path, "-an",
                 "-vf", f"select='isnan(prev_selected_t)+gte(t-prev_selected_t,{step})',scale='min(1280,iw)':-2",
                 "-fps_mode", "vfr", "-frames:v", str(MAX_FRAMES), "-q:v", "3", f"{folder}/%05d.jpg"],
                check=True, timeout=7200,
            )
            frames = sorted(Path(folder).glob("*.jpg"))
            for number, frame in enumerate(frames):
                if number % 20 == 0:
                    wait_while_watching()
                for vector, box, score in find_faces(frame):
                    weight = score * (box["x2"] - box["x1"])
                    likeness = [float(vector @ p["total"] / np.linalg.norm(p["total"])) for p in people]
                    if likeness and max(likeness) >= SAME_IN_VIDEO:
                        person = people[int(np.argmax(likeness))]
                        person["total"] += vector
                        person["seen"] += 1
                        if weight > person["weight"]:
                            person.update(weight=weight, frame=frame, box=box)
                    else:
                        people.append({"total": vector.copy(), "seen": 1, "weight": weight, "frame": frame, "box": box})

            # A single sighting in a longer video is usually a blur or a picture on the wall.
            needed = 2 if len(frames) > 15 else 1
            for person in (p for p in people if p["seen"] >= needed):
                embedding = person["total"] / np.linalg.norm(person["total"])
                face_id = run("INSERT INTO faces (video_id, seen, embedding) VALUES (?, ?, ?)",
                              (video["Id"], person["seen"], embedding.astype(np.float32).tobytes()))
                box = person["box"]
                side = int(max(box["x2"] - box["x1"], box["y2"] - box["y1"]) * 1.5)
                x = max(0, int((box["x1"] + box["x2"] - side) / 2))
                y = max(0, int((box["y1"] + box["y2"] - side) / 2))
                subprocess.run(
                    ["ffmpeg", "-v", "error", "-nostdin", "-y", "-i", str(person["frame"]), "-vf",
                     f"crop='min({side},iw-{x})':'min({side},ih-{y})':{x}:{y},scale=160:160", str(CROPS / f"{face_id}.jpg")],
                    check=True, timeout=60,
                )

    def worker():
        while True:
            try:
                if enabled():
                    done = {r["video_id"] for r in rows("SELECT video_id FROM face_scans")}
                    waiting = [v for v in scannable() if v["Id"] not in done]
                    # Short ones first, so there is something to name quickly.
                    waiting.sort(key=lambda v: v.get("RunTimeTicks") or 0)
                    for video in waiting:
                        if not enabled():
                            break
                        wait_while_watching()
                        state["current"] = video.get("Name")
                        error = None
                        run("DELETE FROM faces WHERE video_id = ? AND person_id IS NULL", (video["Id"],))
                        try:
                            scan(video)
                        except requests.ConnectionError:
                            raise  # the face model is down; try this video again later
                        except Exception as exc:
                            error = str(exc)[:200]
                            print(f"[ClearFin] face scan of {video.get('Name')} failed: {exc}", flush=True)
                        run("INSERT OR REPLACE INTO face_scans VALUES (?, ?, ?)", (video["Id"], error, time.time()))
            except Exception as exc:
                print(f"[ClearFin] face scan: {exc}", flush=True)
            state["current"] = None
            time.sleep(60)

    # ── Grouping ──────────────────────────────────────────────────────────

    def vectors(faces):
        return np.stack([np.frombuffer(f["embedding"], dtype=np.float32) for f in faces])

    def group_unnamed(faces):
        groups = []
        centres = np.zeros((len(faces), 512), dtype=np.float32)
        for face in sorted(faces, key=lambda f: -f["seen"]):
            vector = np.frombuffer(face["embedding"], dtype=np.float32)
            if groups:
                likeness = centres[:len(groups)] @ vector
                best = int(np.argmax(likeness))
                if likeness[best] >= SAME_ACROSS_VIDEOS:
                    group = groups[best]
                    group["faces"].append(face)
                    group["total"] += vector
                    centres[best] = group["total"] / np.linalg.norm(group["total"])
                    continue
            centres[len(groups)] = vector
            groups.append({"faces": [face], "total": vector.copy()})
        return groups

    def suggest(group, named):
        """Best match against any confirmed appearance, so a child's different ages all count."""
        centre = group["total"] / np.linalg.norm(group["total"])
        turned_down = {p for f in group["faces"] for p in f["rejected"].split(",") if p}
        best, name = SAME_ACROSS_VIDEOS, None
        for person_id, (person_name, known) in named.items():
            score = float(np.max(known @ centre))
            if score >= best and str(person_id) not in turned_down:
                best, name = score, person_name
        return name

    # ── Collections ───────────────────────────────────────────────────────

    def sync_collection(person_id, create=False):
        person = rows("SELECT name FROM face_people WHERE id = ?", (person_id,))
        if not person:
            return
        name = person[0]["name"]
        box = next((c for c in collections() if c["Name"].lower() == name.lower()), None)
        if box is None and not create:
            return
        box_id = box["Id"] if box else make_collection(name)
        faces = rows("SELECT video_id, person_id, rejected FROM faces")
        wanted = {f["video_id"] for f in faces if f["person_id"] == person_id}
        unwanted = {f["video_id"] for f in faces if str(person_id) in f["rejected"].split(",")} - wanted
        present = {v["Id"] for v in library_videos()}
        add = sorted(wanted & present)
        for start in range(0, len(add), 50):
            jf("POST", f"/Collections/{box_id}/Items", params={"ids": ",".join(add[start:start + 50])})
        drop = sorted(unwanted)
        for start in range(0, len(drop), 50):
            jf("DELETE", f"/Collections/{box_id}/Items", params={"ids": ",".join(drop[start:start + 50])})

    # ── Routes ────────────────────────────────────────────────────────────

    @bp.route("/api/home/faces", methods=["GET"])
    def people_overview():
        videos = {v["Id"]: v for v in scannable()}
        faces = [f for f in rows("SELECT * FROM faces WHERE ignored = 0") if f["video_id"] in videos]
        done = {r["video_id"] for r in rows("SELECT video_id FROM face_scans")}

        def describe(face):
            v = videos[face["video_id"]]
            return {"id": face["id"], "video": v.get("Name"), "date": v.get("PremiereDate")}

        people, named = [], {}
        for p in rows("SELECT * FROM face_people ORDER BY name"):
            mine = sorted((f for f in faces if f["person_id"] == p["id"]), key=lambda f: -f["seen"])
            if not mine:
                continue
            named[p["id"]] = (p["name"], vectors(mine))
            people.append({"id": p["id"], "name": p["name"], "birthday": p.get("birthday"),
                           "videos": len({f["video_id"] for f in mine}),
                           "faces": [describe(f) for f in mine]})

        groups = group_unnamed([f for f in faces if f["person_id"] is None])
        groups.sort(key=lambda g: (-len(g["faces"]), -sum(f["seen"] for f in g["faces"])))
        titles = {c["Name"].lower() for c in collections()}
        for p in people:
            p["collection"] = p["name"].lower() in titles
        return jsonify({
            "scan": {"on": enabled(), "done": len(done & set(videos)), "total": len(videos), **state},
            "people": people,
            "groups": [{"faces": [describe(f) for f in g["faces"]], "suggestion": suggest(g, named)}
                       for g in groups[:60]],
            "more": max(0, len(groups) - 60),
        })

    @bp.route("/api/home/faces/crop/<int:face_id>", methods=["GET"])
    def crop(face_id):
        path = CROPS / f"{face_id}.jpg"
        return send_file(path, max_age=3600) if path.exists() else Response(status=404)

    @bp.route("/api/home/faces/scan", methods=["POST"])
    def set_scanning():
        on = bool((request.get_json(silent=True) or {}).get("on"))
        run("INSERT OR REPLACE INTO face_settings VALUES ('scan', ?)", ("on" if on else "off",))
        return jsonify({"ok": True})

    def ids(value):
        return [int(i) for i in value or []]

    @bp.route("/api/home/faces/name", methods=["POST"])
    def name_faces():
        data = request.get_json(silent=True) or {}
        name = str(data.get("name", "")).strip()[:80]
        chosen, left_out = ids(data.get("faces")), ids(data.get("notThem"))
        if not name or not chosen:
            return fail("Type a name and leave at least one face ticked")
        run("INSERT OR IGNORE INTO face_people (name) VALUES (?)", (name,))
        person_id = rows("SELECT id FROM face_people WHERE name = ?", (name,))[0]["id"]
        for face_id in chosen:
            run("UPDATE faces SET person_id = ? WHERE id = ?", (person_id, face_id))
        for face_id in left_out:
            run("UPDATE faces SET rejected = rejected || ? WHERE id = ?", (f",{person_id}", face_id))
        sync_collection(person_id)
        return jsonify({"ok": True})

    @bp.route("/api/home/faces/ignore", methods=["POST"])
    def ignore_faces():
        for face_id in ids((request.get_json(silent=True) or {}).get("faces")):
            run("UPDATE faces SET ignored = 1 WHERE id = ?", (face_id,))
        return jsonify({"ok": True})

    @bp.route("/api/home/faces/<int:face_id>/not-them", methods=["POST"])
    def not_them(face_id):
        face = rows("SELECT person_id FROM faces WHERE id = ?", (face_id,))
        if not face or face[0]["person_id"] is None:
            return fail("No such face", 404)
        person_id = face[0]["person_id"]
        run("UPDATE faces SET person_id = NULL, rejected = rejected || ? WHERE id = ?", (f",{person_id}", face_id))
        sync_collection(person_id)
        return jsonify({"ok": True})

    @bp.route("/api/home/people/<int:person_id>", methods=["PUT"])
    def rename_person(person_id):
        """Renaming to someone who already exists joins the two."""
        name = str((request.get_json(silent=True) or {}).get("name", "")).strip()[:80]
        person = rows("SELECT name FROM face_people WHERE id = ?", (person_id,))
        if not person:
            return fail("No such person", 404)
        if not name:
            return fail("Type a name")
        old = person[0]["name"]
        boxes = {c["Name"].lower(): c["Id"] for c in collections()}
        other = rows("SELECT id, name FROM face_people WHERE name = ? AND id != ?", (name, person_id))
        if not other and name.lower() != old.lower() and name.lower() in boxes:
            return fail("A collection already has that name")
        box = boxes.get(old.lower())

        if not other:
            run("UPDATE face_people SET name = ? WHERE id = ?", (name, person_id))
            if box:
                rename_collection(box, name)
            return jsonify({"ok": True})

        keep = other[0]["id"]
        run("UPDATE faces SET person_id = ? WHERE person_id = ?", (keep, person_id))
        run("UPDATE faces SET rejected = rejected || ? WHERE instr(rejected || ',', ?) > 0",
            (f",{keep}", f",{person_id},"))
        run("DELETE FROM face_people WHERE id = ?", (person_id,))
        theirs = boxes.get(other[0]["name"].lower())
        if box and not theirs:
            # Only the old name has a collection: it becomes theirs.
            rename_collection(box, other[0]["name"])
        sync_collection(keep)
        if box and theirs:
            jf("DELETE", f"/Items/{box}")
        return jsonify({"ok": True, "joined": other[0]["name"]})

    @bp.route("/api/home/people/<int:person_id>/collection", methods=["POST"])
    def person_collection(person_id):
        sync_collection(person_id, create=True)
        return jsonify({"ok": True})

    return lambda: threading.Thread(target=worker, daemon=True).start()
