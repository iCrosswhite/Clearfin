"""
Sub-groups inside collections, worked out automatically, plus ones you make
yourself. A collection named after a person is only grouped by hand.

Vacation videos taken within ten days of each other are one trip, named after
where most of them were filmed. Birthday videos are matched to whoever had a
birthday around that date; people who share a day share the group.

The result is written to each video as a tag such as
"Vacation: Laguna Beach 2025", which the phone and TV apps read directly. Any
other collection is split by season: "Spring Piano Recital 2025".
"""

import json
import math
import os
import subprocess
import threading
import time
from collections import Counter
from datetime import date, datetime

import requests
from flask import jsonify, request

TRIP_DAYS = 10
# A party can be a while after the day itself, seldom long before it.
DAYS_BEFORE, DAYS_AFTER = 14, 21
NEARBY_KM = 40
SEASONS = ("Winter", "Spring", "Summer", "Fall")


def kind_of(collection_name):
    return {"vacation": "trip", "vacations": "trip", "birthday": "birthday",
            "birthdays": "birthday"}.get(collection_name.strip().lower(), "season")


def ordinal(n):
    return f"{n}{'th' if 10 <= n % 100 <= 20 else {1: 'st', 2: 'nd', 3: 'rd'}.get(n % 10, 'th')}"


def km(a, b):
    lat1, lon1, lat2, lon2 = map(math.radians, (*a, *b))
    x = (lon2 - lon1) * math.cos((lat1 + lat2) / 2)
    return 6371 * math.hypot(x, lat2 - lat1)


def day_of(video):
    try:
        return datetime.fromisoformat(video["PremiereDate"][:19]).date()
    except (KeyError, TypeError, ValueError):
        return None


def trips(videos, places, names, own=()):
    """videos: one per clip. Returns {video id: group name}."""
    clusters = []
    for video in sorted((v for v in videos if day_of(v)), key=day_of):
        if clusters and (day_of(video) - day_of(clusters[-1][0])).days < TRIP_DAYS:
            clusters[-1].append(video)
        else:
            clusters.append([video])

    titles = []
    for cluster in clusters:
        start = day_of(cluster[0])
        known = [places[v["Id"]] for v in cluster if v["Id"] in places]
        title = None
        # The town if most of the trip was in one, otherwise the state or country.
        for level in ("city", "state", "country"):
            found = Counter(p[level] for p in known if p.get(level))
            if found:
                place, count = found.most_common(1)[0]
                if count >= 0.6 * sum(found.values()):
                    title = f"{place} {start.year}"
                    break
        titles.append(title or f"Trip {start:%B %Y}")

    repeated = {t for t, n in Counter(titles).items() if n > 1}
    result = {}
    for cluster, title in zip(clusters, titles):
        if title in repeated:
            title = f"{title} ({day_of(cluster[0]):%B})"
        # A renamed trip keeps its name as videos join it. A group you split
        # off yourself ("own") leaves the rest of the trip alone.
        chosen = Counter(names[v["Id"]] for v in cluster if v["Id"] in names and v["Id"] not in own)
        title = chosen.most_common(1)[0][0] if chosen else title
        for video in cluster:
            result[video["Id"]] = names.get(video["Id"], title)
    return result


def seasons(videos, collection, names, own=()):
    """One group for each season of each year, such as "Fall Piano Recital 2025"."""
    clusters = {}
    for video in sorted((v for v in videos if day_of(v)), key=day_of):
        when = day_of(video)
        # January and February belong to the winter that began in December.
        key = (when.year - (when.month < 3), when.month // 3 % 4)
        clusters.setdefault(key, []).append(video)

    result = {}
    for (_, season), cluster in clusters.items():
        title = f"{SEASONS[season]} {collection} {day_of(cluster[0]).year}"
        # As with trips, a renamed season keeps its name as videos join it.
        chosen = Counter(names[v["Id"]] for v in cluster if v["Id"] in names and v["Id"] not in own)
        if chosen and chosen.most_common(1)[0][1] * 2 > len(cluster):
            title = chosen.most_common(1)[0][0]
        for video in cluster:
            result[video["Id"]] = names.get(video["Id"], title)
    return result


def birthdays(videos, people, names):
    """
    people: [(name, birthday date)]. Those who share a day share the party.
    """
    def candidates(when):
        near = []
        for name, born in people:
            for year in (when.year - 1, when.year, when.year + 1):
                try:
                    birthday = born.replace(year=year)
                except ValueError:  # 29 February
                    birthday = date(year, 3, 1)
                offset = (when - birthday).days
                if -DAYS_BEFORE <= offset <= DAYS_AFTER and year > born.year:
                    near.append((abs(offset), birthday, name, year - born.year))
        if not near:
            return []
        closest = min(n[0] for n in near)
        return sorted((n[2], n[3]) for n in near if n[0] == closest)

    result = {}
    for video in videos:
        when = day_of(video)
        found = candidates(when) if when else []
        if found:
            title = " & ".join(f"{n}'s {ordinal(age)}" for n, age in sorted(found, key=lambda f: -f[1])) + " Birthday"
        else:
            title = f"Other birthdays {when.year}" if when else "Other birthdays"
        result[video["Id"]] = names.get(video["Id"], title)
    return result


def register(bp, *, get_db, jf, library_videos, same_clip, collections, admin_id, set_tags, immich,
             approved_paths, fail):
    wake = threading.Event()
    with get_db() as conn:
        conn.execute("""CREATE TABLE IF NOT EXISTS video_places (
            video_id TEXT PRIMARY KEY, city TEXT, state TEXT, country TEXT, lat REAL, lon REAL)""")
        conn.execute("""CREATE TABLE IF NOT EXISTS group_names (
            video_id TEXT NOT NULL, box_id TEXT NOT NULL, name TEXT NOT NULL, PRIMARY KEY (video_id, box_id))""")
        if "own" not in {r["name"] for r in conn.execute("PRAGMA table_info(group_names)")}:
            conn.execute("ALTER TABLE group_names ADD COLUMN own INTEGER NOT NULL DEFAULT 0")
        # The tags written to videos, so that only those are ever taken off again.
        conn.execute("CREATE TABLE IF NOT EXISTS group_tags (video_id TEXT NOT NULL, tag TEXT NOT NULL)")
        if "birthday" not in {r["name"] for r in conn.execute("PRAGMA table_info(face_people)")}:
            conn.execute("ALTER TABLE face_people ADD COLUMN birthday TEXT")
        conn.commit()

    def rows(sql, args=()):
        with get_db() as conn:
            return [dict(r) for r in conn.execute(sql, args)]

    def run(sql, args=()):
        with get_db() as conn:
            conn.execute(sql, args)
            conn.commit()

    def run_many(sql, many):
        if many:
            with get_db() as conn:
                conn.executemany(sql, many)

    # ── Working out the groups ────────────────────────────────────────────

    def compute(videos, boxes):
        """boxes: [(box, member ids)]. Returns {box id: {video id: group}} for every copy."""
        clips = {}
        for v in videos:
            clips.setdefault(same_clip(v), []).append(v)
        places = {r["video_id"]: r for r in rows("SELECT * FROM video_places WHERE city IS NOT NULL OR state IS NOT NULL")}
        people = [(r["name"], date.fromisoformat(r["birthday"]))
                  for r in rows("SELECT name, birthday FROM face_people WHERE birthday IS NOT NULL AND birthday != ''")]
        named = {r["name"].strip().lower() for r in rows("SELECT name FROM face_people WHERE name IS NOT NULL")}
        result = {}
        for box, members in boxes:
            kind = None if box["Name"].strip().lower() in named else kind_of(box["Name"])
            inside = [copies for copies in clips.values() if any(c["Id"] in members for c in copies)]
            firsts = [copies[0] for copies in inside]
            saved = {r["video_id"]: r for r in rows("SELECT * FROM group_names WHERE box_id = ?", (box["Id"],))}
            names, place, own = {}, {}, set()
            for copies in inside:
                first = copies[0]["Id"]
                for c in copies:
                    if c["Id"] in saved:
                        names[first] = saved[c["Id"]]["name"]
                        if saved[c["Id"]]["own"]:
                            own.add(first)
                    if c["Id"] in places:
                        place[first] = places[c["Id"]]
            if kind == "trip":
                groups = trips(firsts, place, names, own)
            elif kind == "birthday":
                groups = birthdays(firsts, people, names)
            elif kind == "season":
                groups = seasons(firsts, box["Name"].strip(), names, own)
            else:
                groups = names
            result[box["Id"]] = {c["Id"]: groups[copies[0]["Id"]]
                                 for copies in inside for c in copies if copies[0]["Id"] in groups}
        return result

    def members_of(boxes):
        user = admin_id()
        return [(box, {m["Id"] for m in jf("GET", "/Items", params={"ParentId": box["Id"], "userId": user}).get("Items", [])})
                for box in boxes]

    # ── Where videos were filmed ──────────────────────────────────────────

    known_points = []       # (lat, lon, place) from Immich, which has already named them
    points_at = [0.0]

    def gazetteer():
        if time.time() - points_at[0] > 6 * 3600:
            known_points.clear()
            for kind in ("IMAGE", "VIDEO"):
                page = 1
                while page:
                    found = immich("POST", "/search/metadata", json={
                        "type": kind, "withExif": True, "page": int(page), "size": 1000}).json()["assets"]
                    for a in found["items"]:
                        e = a.get("exifInfo") or {}
                        if e.get("latitude") is not None and e.get("city"):
                            known_points.append((e["latitude"], e["longitude"], e))
                    page = found.get("nextPage")
            points_at[0] = time.time()
        return known_points

    def reverse_geocode(spot):
        """Immich's own map lookup. Only works if the API key also has map.search."""
        try:
            found = immich("GET", "/map/reverse-geocode", params={"lat": spot[0], "lon": spot[1]}).json()
        except requests.HTTPError:
            return None
        return found[0] if found else None

    def file_location(path):
        out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format_tags", "-of", "json", path],
                             capture_output=True, text=True, timeout=120).stdout
        tags = json.loads(out or "{}").get("format", {}).get("tags", {})
        for key, value in tags.items():
            if "location" in key.lower():
                # ISO 6709: +30.3240-086.1530+005.000/
                parts = value.strip("/").replace("-", " -").replace("+", " +").split()
                if len(parts) >= 2:
                    return float(parts[0]), float(parts[1])
        return None

    def look_up(videos, members):
        have = {r["video_id"] for r in rows("SELECT video_id FROM video_places")}
        assets = approved_paths()
        for v in videos:
            if v["Id"] not in members or v["Id"] in have:
                continue
            try:
                exif, spot = {}, None
                if v.get("Path") in assets:
                    exif = immich("GET", f"/assets/{assets[v['Path']]}").json().get("exifInfo") or {}
                    if exif.get("latitude") is not None:
                        spot = (exif["latitude"], exif["longitude"])
                else:
                    spot = file_location(v["Path"].replace("/data", "/media", 1))
                if spot and not exif.get("city"):
                    near = min(gazetteer(), key=lambda p: km(spot, p[:2]), default=None)
                    if near and km(spot, near[:2]) <= NEARBY_KM:
                        exif = near[2]
                if spot and not exif.get("city"):
                    exif = reverse_geocode(spot) or exif
                run("INSERT OR REPLACE INTO video_places VALUES (?, ?, ?, ?, ?, ?)",
                    (v["Id"], exif.get("city"), exif.get("state"), exif.get("country"), *(spot or (None, None))))
            except (requests.RequestException, OSError, ValueError, subprocess.SubprocessError) as exc:
                print(f"[ClearFin] location of {v.get('Name')}: {exc}", flush=True)

    # ── Keeping the tags up to date ───────────────────────────────────────

    def sync():
        videos = library_videos()
        boxes = members_of(collections())
        look_up(videos, {m for box, members in boxes if kind_of(box["Name"]) == "trip" for m in members})
        computed = compute(videos, boxes)
        wanted = {}
        for box, _ in boxes:
            for video_id, group in computed.get(box["Id"], {}).items():
                wanted.setdefault(video_id, set()).add(f"{box['Name']}: {group}")
        prefixes = ("vacation: ", "vacations: ", "birthday: ", "birthdays: ")
        written = {}
        for r in rows("SELECT * FROM group_tags"):
            written.setdefault(r["video_id"], set()).add(r["tag"])
        # Recorded before the tags change, and in one write: hundreds of separate
        # ones kept the database locked against the rest of the server.
        run_many("INSERT INTO group_tags VALUES (?, ?)",
                 [(v["Id"], tag) for v in videos for tag in wanted.get(v["Id"], set()) - written.get(v["Id"], set())])
        changed, dropped = 0, []
        for v in videos:
            ours = written.get(v["Id"], set())
            have = {t for t in v.get("Tags") or [] if t in ours or t.lower().startswith(prefixes)}
            want = wanted.get(v["Id"], set())
            if have != want:
                set_tags(v["Id"], add=sorted(want - have), remove=have - want)
                changed += 1
            dropped += [(v["Id"], tag) for tag in ours - want]
        run_many("DELETE FROM group_tags WHERE video_id = ? AND tag = ?", dropped)
        if changed:
            print(f"[ClearFin] updated groups on {changed} videos", flush=True)

    def worker():
        while True:
            try:
                sync()
            except Exception as exc:
                print(f"[ClearFin] grouping: {exc}", flush=True)
            wake.wait(300)
            time.sleep(10)          # let a burst of changes finish
            wake.clear()

    # ── Routes ────────────────────────────────────────────────────────────

    @bp.after_request
    def regroup_after_changes(response):
        if request.method != "GET" and response.status_code < 300:
            wake.set()
        return response

    @bp.route("/api/home/collections/<box_id>/group-name", methods=["POST"])
    def name_group(box_id):
        """Gives these videos' group a name of your own. A blank name goes back to automatic."""
        if box_id not in {c["Id"] for c in collections()}:
            return fail("No such collection", 404)
        data = request.get_json(silent=True) or {}
        name = str(data.get("name", "")).strip()[:80]
        wanted = set(data.get("videos") or [])
        videos = library_videos()
        keys = {same_clip(v) for v in videos if v["Id"] in wanted}
        for v in videos:
            if same_clip(v) not in keys:
                continue
            if name:
                # Renaming a group you made keeps it your own.
                run("""INSERT INTO group_names (video_id, box_id, name, own) VALUES (?, ?, ?, ?)
                       ON CONFLICT (video_id, box_id) DO UPDATE SET name = excluded.name, own = MAX(own, excluded.own)""",
                    (v["Id"], box_id, name, int(bool(data.get("own")))))
            else:
                run("DELETE FROM group_names WHERE video_id = ? AND box_id = ?", (v["Id"], box_id))
        return jsonify({"ok": True})

    @bp.route("/api/home/people/<int:person_id>/birthday", methods=["PUT"])
    def set_birthday(person_id):
        value = str((request.get_json(silent=True) or {}).get("birthday") or "")
        if value:
            try:
                date.fromisoformat(value)
            except ValueError:
                return fail("That isn't a date")
        run("UPDATE face_people SET birthday = ? WHERE id = ?", (value or None, person_id))
        return jsonify({"ok": True})

    return compute, lambda: threading.Thread(target=worker, daemon=True).start()
