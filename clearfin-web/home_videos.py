"""
The "Home Videos" page: collections, hiding, and copying videos from Immich.

Collections are ordinary Jellyfin collections (tagged so they can be told apart
from the movie ones), and hiding is an ordinary Jellyfin tag, so the Apple TV
and phone apps see both without asking this server. The only video file ever
deleted is a copy this page made from Immich, when you unapprove it, and only
while Immich still has the original.
"""

import os
import queue
import re
import threading
import time
from pathlib import Path

import requests
from flask import Blueprint, Response, jsonify, request

import faces
import groups

IMMICH_URL = os.environ.get("IMMICH_URL", "http://10.0.4.71:2283").rstrip("/")
IMMICH_API_KEY = os.environ.get("IMMICH_API_KEY", "")
# The one folder this server is allowed to write into (see docker-compose).
IMPORT_ROOT = Path(os.environ.get("HOME_VIDEOS_DIR", "/homevideos"))
IMPORT_FOLDER = "From Immich"

COLLECTION_TAG = "Clearfin Home"
HIDDEN_TAG = "Hidden"
KIDS_TAG = "Kids"

ID_RE = re.compile(r"^[0-9a-fA-F-]{32,36}$")


def create_blueprint(jellyfin_url, jellyfin_key, get_db):
    bp = Blueprint("home_videos", __name__)
    jobs = queue.Queue()
    # Jellyfin item updates replace the whole item, so do them one at a time.
    write_lock = threading.Lock()

    with get_db() as conn:
        conn.execute("""
            CREATE TABLE IF NOT EXISTS immich_imports (
                asset_id   TEXT PRIMARY KEY,
                name       TEXT,
                path       TEXT,
                kids       INTEGER NOT NULL DEFAULT 0,
                status     TEXT NOT NULL,
                error      TEXT,
                updated_at REAL NOT NULL
            )
        """)
        conn.execute("CREATE TABLE IF NOT EXISTS collection_names (box_id TEXT PRIMARY KEY, name TEXT NOT NULL)")
        conn.execute("CREATE TABLE IF NOT EXISTS immich_dismissed (asset_id TEXT PRIMARY KEY, at REAL NOT NULL)")
        conn.execute("CREATE TABLE IF NOT EXISTS immich_info (asset_id TEXT PRIMARY KEY, name TEXT, date TEXT)")
        conn.commit()

    # ── Jellyfin ──────────────────────────────────────────────────────────

    def jf(method, path, **kwargs):
        r = requests.request(
            method, f"{jellyfin_url}{path}",
            headers={"Authorization": f'MediaBrowser Token="{jellyfin_key}"'},
            timeout=kwargs.pop("timeout", 30), **kwargs,
        )
        r.raise_for_status()
        return r.json() if r.content and "json" in r.headers.get("Content-Type", "") else None

    def admin_id():
        for user in jf("GET", "/Users"):
            if user.get("Policy", {}).get("IsAdministrator"):
                return user["Id"]
        raise RuntimeError("Jellyfin has no administrator account")

    def library():
        for folder in jf("GET", "/Library/VirtualFolders"):
            if folder.get("CollectionType") == "homevideos":
                return folder
        raise RuntimeError("Jellyfin has no home videos library")

    def library_videos():
        folder = library()
        found = jf("GET", "/Items", params={
            "ParentId": folder["ItemId"], "Recursive": "true",
            "IncludeItemTypes": "Video", "Fields": "Path,Tags",
        }).get("Items", [])
        # An unapproved copy stays listed until Jellyfin finishes rescanning.
        copies = f"{folder['Locations'][0].rstrip('/')}/{IMPORT_FOLDER}/"
        return [v for v in found
                if not (v.get("Path") or "").startswith(copies)
                or (IMPORT_ROOT / IMPORT_FOLDER / v["Path"][len(copies):]).exists()]

    def approved_paths():
        """Jellyfin path of each approved copy, mapped to its Immich id."""
        root = library()["Locations"][0].rstrip("/")
        return {f"{root}/{Path(r['path']).relative_to(IMPORT_ROOT)}": asset_id
                for asset_id, r in import_rows().items() if r["status"] in ("done", "error") and r["path"]}

    def collections():
        return jf("GET", "/Items", params={
            "IncludeItemTypes": "BoxSet", "Recursive": "true",
            "Tags": COLLECTION_TAG, "SortBy": "SortName",
        }).get("Items", [])

    def make_collection(name):
        created = jf("POST", "/Collections", params={"name": name})
        # Kids tag: the Children profile only sees what carries it.
        set_tags(created["Id"], add=[COLLECTION_TAG, KIDS_TAG])
        keep_as_typed(created["Id"], name)
        for seconds in (15, 45):
            later = threading.Timer(seconds, check_names)
            later.daemon = True
            later.start()
        return created["Id"]

    def keep_as_typed(box_id, name):
        """
        Jellyfin looks new collections up in an online movie database, which
        renamed "Daddy" to a film series of a similar name. Put our name back,
        drop what it fetched, and lock the collection against further lookups.
        """
        with get_db() as conn:
            conn.execute("INSERT OR REPLACE INTO collection_names VALUES (?, ?)", (box_id, name))
            conn.commit()
        with write_lock:
            item = jf("GET", f"/Users/{admin_id()}/Items/{box_id}")
            images = list(item.get("ImageTags") or {}) + ["Backdrop"] * len(item.get("BackdropImageTags") or [])
            item.update(Name=name, ForcedSortName="", Overview="", ProviderIds={}, Genres=[], Studios=[],
                        People=[], Taglines=[], ProductionYear=None, PremiereDate=None, EndDate=None,
                        CommunityRating=None, OfficialRating="", LockData=True)
            jf("POST", f"/Items/{box_id}", json=item)
            for kind in reversed(images):
                jf("DELETE", f"/Items/{box_id}/Images/{kind}" + ("/0" if kind == "Backdrop" else ""))

    def set_tags(item_id, add=(), remove=()):
        with write_lock:
            item = jf("GET", f"/Users/{admin_id()}/Items/{item_id}")
            old = item.get("Tags") or []
            new = [t for t in old if t not in remove]
            new += [t for t in add if t not in new]
            if new != old:
                item["Tags"] = new
                jf("POST", f"/Items/{item_id}", json=item)

    def same_clip(video):
        """The same clip can sit in two folders; the apps show it once."""
        return (video.get("Name"), video.get("PremiereDate"), video.get("RunTimeTicks"))

    def copies_of(video_id):
        videos = library_videos()
        target = next((v for v in videos if v["Id"] == video_id), None)
        if target is None:
            return []
        return [v["Id"] for v in videos if same_clip(v) == same_clip(target)]

    def is_special(video):
        parts = (video.get("Path") or "").split("/")[:-1]
        return any(p.lower() == "special" for p in parts)

    def fail(message, code=400):
        return jsonify({"error": message}), code

    @bp.errorhandler(Exception)
    def on_error(exc):
        print(f"[ClearFin] home videos: {exc}", flush=True)
        return fail("That didn't work. The server log has the details.", 502)

    # ── Videos and collections ────────────────────────────────────────────

    @bp.route("/api/home", methods=["GET"])
    def overview():
        user = admin_id()
        found = []
        membership = {}
        for box in collections():
            members = jf("GET", "/Items", params={"ParentId": box["Id"], "userId": user}).get("Items", [])
            for m in members:
                membership.setdefault(m["Id"], set()).add(box["Id"])
            found.append({"id": box["Id"], "name": box["Name"], "members": [m["Id"] for m in members]})

        clips = {}
        approved = approved_paths()
        everything = library_videos()
        grouped = compute_groups(everything, [({"Id": g["id"], "Name": g["name"]}, set(g["members"])) for g in found])
        for v in everything:
            clip = clips.get(same_clip(v))
            if clip is None:
                clip = clips[same_clip(v)] = {
                    "id": v["Id"], "name": v.get("Name"), "date": v.get("PremiereDate"),
                    "ticks": v.get("RunTimeTicks"), "hidden": False, "special": False,
                    "collections": set(), "approved": None,
                }
            clip["approved"] = clip["approved"] or approved.get(v.get("Path"))
            clip["hidden"] |= HIDDEN_TAG in (v.get("Tags") or [])
            clip["special"] |= is_special(v)
            clip["collections"] |= membership.get(v["Id"], set())

        videos = sorted(clips.values(), key=lambda c: c["date"] or "", reverse=True)
        for c in videos:
            c["groups"] = {box: names[c["id"]] for box, names in grouped.items() if c["id"] in names}
            c["collections"] = sorted(c["collections"])
        shown = {c["id"] for c in videos}
        for g in found:
            g["count"] = sum(1 for c in videos if g["id"] in c["collections"] and not (c["hidden"] or c["special"]))
            g["members"] = [m for m in g["members"] if m in shown]
        return jsonify({"videos": videos, "collections": found})

    @bp.route("/api/home/thumb/<item_id>", methods=["GET"])
    def thumb(item_id):
        if not ID_RE.match(item_id):
            return fail("Bad id")
        r = requests.get(
            f"{jellyfin_url}/Items/{item_id}/Images/Primary",
            headers={"Authorization": f'MediaBrowser Token="{jellyfin_key}"'},
            params={"maxWidth": 420, "quality": 85}, timeout=15,
        )
        return Response(r.content, r.status_code, content_type=r.headers.get("Content-Type", "image/jpeg"),
                        headers={"Cache-Control": "private, max-age=86400"})

    @bp.route("/api/home/collections", methods=["POST"])
    def create_collection():
        name = str((request.get_json(silent=True) or {}).get("name", "")).strip()[:80]
        if not name:
            return fail("Give the collection a name")
        if any(c["Name"].lower() == name.lower() for c in collections()):
            return fail("There's already a collection with that name")
        return jsonify({"id": make_collection(name), "name": name})

    @bp.route("/api/home/collections/<box_id>", methods=["DELETE"])
    def delete_collection(box_id):
        # Only ever a collection this page made: the id must be in that list,
        # so this can't be pointed at a video or a movie.
        if box_id not in {c["Id"] for c in collections()}:
            return fail("No such collection", 404)
        jf("DELETE", f"/Items/{box_id}")

        # Jellyfin can still be saving recent additions, which brings a deleted
        # collection back. Look again shortly and remove it if it did.
        def make_sure():
            try:
                if box_id in {c["Id"] for c in collections()}:
                    jf("DELETE", f"/Items/{box_id}")
            except Exception as exc:
                print(f"[ClearFin] collection delete check: {exc}", flush=True)

        for delay in (45, 180):
            threading.Timer(delay, make_sure).start()
        return jsonify({"ok": True})

    @bp.route("/api/home/collections/<box_id>/videos", methods=["POST"])
    def add_to_collection(box_id):
        if box_id not in {c["Id"] for c in collections()}:
            return fail("No such collection", 404)
        wanted = set((request.get_json(silent=True) or {}).get("videos") or [])
        ids = [v["Id"] for v in library_videos() if v["Id"] in wanted]
        if not ids:
            return fail("Pick some videos first")
        # In batches, so the request line stays a sensible length.
        for start in range(0, len(ids), 50):
            jf("POST", f"/Collections/{box_id}/Items", params={"ids": ",".join(ids[start:start + 50])})
        return jsonify({"ok": True, "added": len(ids)})

    @bp.route("/api/home/videos/<item_id>", methods=["PUT"])
    def update_video(item_id):
        data = request.get_json(silent=True) or {}
        ids = copies_of(item_id)
        if not ids:
            return fail("No such video", 404)

        if "hidden" in data:
            for i in ids:
                if data["hidden"]:
                    set_tags(i, add=[HIDDEN_TAG])
                else:
                    set_tags(i, remove=[HIDDEN_TAG])

        if "collections" in data:
            wanted = set(data["collections"])
            user = admin_id()
            for box in collections():
                members = {m["Id"] for m in jf("GET", "/Items", params={"ParentId": box["Id"], "userId": user}).get("Items", [])}
                have = [i for i in ids if i in members]
                if box["Id"] in wanted and not have:
                    jf("POST", f"/Collections/{box['Id']}/Items", params={"ids": item_id})
                elif box["Id"] not in wanted and have:
                    jf("DELETE", f"/Collections/{box['Id']}/Items", params={"ids": ",".join(have)})
        return jsonify({"ok": True})

    # ── Immich ────────────────────────────────────────────────────────────

    def immich(method, path, **kwargs):
        r = requests.request(method, f"{IMMICH_URL}/api{path}", headers={"x-api-key": IMMICH_API_KEY},
                             timeout=kwargs.pop("timeout", 30), **kwargs)
        r.raise_for_status()
        return r

    def import_rows():
        with get_db() as conn:
            return {r["asset_id"]: dict(r) for r in conn.execute("SELECT * FROM immich_imports")}

    def set_import(asset_id, **fields):
        fields["updated_at"] = time.time()
        columns = ", ".join(f"{k} = ?" for k in fields)
        with get_db() as conn:
            conn.execute(f"UPDATE immich_imports SET {columns} WHERE asset_id = ?", (*fields.values(), asset_id))
            conn.commit()

    def split_rows():
        """Approved videos (including ones still copying) and dismissed ones."""
        approved = {a: r for a, r in import_rows().items()
                    if r["status"] != "error" or (r["path"] and Path(r["path"]).exists())}
        with get_db() as conn:
            dismissed = {r["asset_id"] for r in conn.execute("SELECT asset_id FROM immich_dismissed")}
        return approved, dismissed - set(approved)

    def card(asset_id, name, date, row):
        return {"id": asset_id, "name": name, "date": date,
                "status": row.get("status"), "error": row.get("error")}

    def describe(ids, rows):
        """Name and date for videos listed from our own records; asked of Immich once."""
        with get_db() as conn:
            known = {r["asset_id"]: (r["name"], r["date"]) for r in conn.execute("SELECT * FROM immich_info")}
        for asset_id in ids:
            if asset_id in known:
                continue
            try:
                a = immich("GET", f"/assets/{asset_id}").json()
            except requests.RequestException:
                known[asset_id] = (rows.get(asset_id, {}).get("name"), None)  # gone from Immich
                continue
            known[asset_id] = (a.get("originalFileName"), a.get("localDateTime") or a.get("fileCreatedAt"))
            with get_db() as conn:
                conn.execute("INSERT OR REPLACE INTO immich_info VALUES (?, ?, ?)", (asset_id, *known[asset_id]))
                conn.commit()
        return known

    @bp.route("/api/home/immich", methods=["GET"])
    def immich_videos():
        if not IMMICH_API_KEY:
            return jsonify({"configured": False, "videos": []})
        page = max(1, request.args.get("page", 1, type=int))
        view = request.args.get("view", "new")
        approved, dismissed = split_rows()
        counts = {"approved": len(approved), "dismissed": len(dismissed)}
        rows = import_rows()

        if view in ("approved", "dismissed"):
            ids = list(approved if view == "approved" else dismissed)
            known = describe(ids, rows)
            ids.sort(key=lambda a: known[a][1] or "", reverse=True)
            videos = [card(a, *known[a], rows.get(a, {})) for a in ids[(page - 1) * 60:page * 60]]
            return jsonify({"configured": True, "videos": videos, "counts": counts,
                            "next": page + 1 if len(ids) > page * 60 else None})

        # New: walk Immich's pages until there's a screenful not yet dealt with.
        videos, following = [], page
        while following and len(videos) < 30:
            found = immich("POST", "/search/metadata", json={
                "type": "VIDEO", "visibility": "timeline", "order": "desc", "page": int(following), "size": 60,
            }).json()["assets"]
            videos += [card(a["id"], a.get("originalFileName"), a.get("localDateTime") or a.get("fileCreatedAt"),
                            rows.get(a["id"], {}))
                       for a in found["items"] if a["id"] not in approved and a["id"] not in dismissed]
            following = found.get("nextPage")
        return jsonify({"configured": True, "videos": videos, "next": following, "counts": counts})

    @bp.route("/api/home/immich/<asset_id>/dismiss", methods=["POST", "DELETE"])
    def immich_dismiss(asset_id):
        if not ID_RE.match(asset_id):
            return fail("Not available", 404)
        with get_db() as conn:
            if request.method == "POST":
                conn.execute("INSERT OR REPLACE INTO immich_dismissed VALUES (?, ?)", (asset_id, time.time()))
            else:
                conn.execute("DELETE FROM immich_dismissed WHERE asset_id = ?", (asset_id,))
            conn.commit()
        return jsonify({"ok": True})

    @bp.route("/api/home/immich/status", methods=["GET"])
    def immich_status():
        return jsonify({k: {"status": v["status"], "error": v["error"]} for k, v in import_rows().items()})

    @bp.route("/api/home/immich/thumb/<asset_id>", methods=["GET"])
    def immich_thumb(asset_id):
        if not IMMICH_API_KEY or not ID_RE.match(asset_id):
            return fail("Not available", 404)
        r = immich("GET", f"/assets/{asset_id}/thumbnail", params={"size": "thumbnail"})
        return Response(r.content, content_type=r.headers.get("Content-Type", "image/webp"),
                        headers={"Cache-Control": "private, max-age=86400"})

    @bp.route("/api/home/immich/play/<asset_id>", methods=["GET"])
    def immich_play(asset_id):
        """Lets a video be watched on the web page before it is approved."""
        if not IMMICH_API_KEY or not ID_RE.match(asset_id):
            return fail("Not available", 404)
        headers = {"x-api-key": IMMICH_API_KEY}
        if "Range" in request.headers:
            headers["Range"] = request.headers["Range"]
        r = requests.get(f"{IMMICH_URL}/api/assets/{asset_id}/video/playback", headers=headers, stream=True, timeout=60)
        passed = {k: r.headers[k] for k in ("Content-Type", "Content-Length", "Content-Range", "Accept-Ranges") if k in r.headers}
        response = Response(r.iter_content(256 * 1024), r.status_code, headers=passed)
        response.call_on_close(r.close)
        return response

    @bp.route("/api/home/immich/<asset_id>", methods=["POST"])
    def immich_add(asset_id):
        if not IMMICH_API_KEY or not ID_RE.match(asset_id):
            return fail("Not available", 404)
        current = import_rows().get(asset_id)
        if current and current["status"] in ("waiting", "copying", "scanning", "done"):
            return jsonify({"status": current["status"]})
        with get_db() as conn:
            conn.execute(
                "INSERT OR REPLACE INTO immich_imports (asset_id, kids, status, updated_at) VALUES (?, 1, 'waiting', ?)",
                (asset_id, time.time()),
            )
            conn.execute("DELETE FROM immich_dismissed WHERE asset_id = ?", (asset_id,))
            conn.commit()
        jobs.put(asset_id)
        return jsonify({"status": "waiting"})

    @bp.route("/api/home/immich/<asset_id>", methods=["DELETE"])
    def immich_remove(asset_id):
        row = import_rows().get(asset_id) if ID_RE.match(asset_id) else None
        if row is None:
            return fail("That video isn't approved", 404)
        if row["status"] in ("copying", "scanning"):
            return fail("It's still being added. Try again in a few minutes.", 409)

        target = Path(row["path"]) if row["path"] else None
        video_ids = []
        if target and target.exists():
            if (IMPORT_ROOT / IMPORT_FOLDER).resolve() not in target.resolve().parents:
                return fail("That file isn't a copy made from Immich", 409)
            # Never remove what might be the only one left.
            try:
                original = immich("GET", f"/assets/{asset_id}").json()
            except requests.RequestException:
                original = None
            if not original or original.get("isTrashed"):
                return fail("Immich no longer has the original, so the copy was kept. Hide it instead.", 409)
            jellyfin_path = next((p for p, a in approved_paths().items() if a == asset_id), None)
            video_ids = [v["Id"] for v in library_videos() if v.get("Path") == jellyfin_path]
            target.unlink()

        with get_db() as conn:
            conn.execute("DELETE FROM immich_imports WHERE asset_id = ?", (asset_id,))
            for video_id in video_ids:
                for face in conn.execute("SELECT id FROM faces WHERE video_id = ?", (video_id,)).fetchall():
                    (faces.CROPS / f"{face['id']}.jpg").unlink(missing_ok=True)
                conn.execute("DELETE FROM faces WHERE video_id = ?", (video_id,))
                conn.execute("DELETE FROM face_scans WHERE video_id = ?", (video_id,))
            conn.commit()
        if target:
            jf("POST", "/Library/Refresh")
        return jsonify({"ok": True})

    def copy_from_immich(asset_id):
        asset = immich("GET", f"/assets/{asset_id}").json()
        if asset.get("type") != "VIDEO":
            raise RuntimeError("Not a video")
        name = Path(asset.get("originalFileName") or f"{asset_id}.mov").name
        year = (asset.get("localDateTime") or "")[:4] or "Undated"
        folder = IMPORT_ROOT / IMPORT_FOLDER / year
        folder.mkdir(parents=True, exist_ok=True)

        target = folder / name
        if target.exists():
            target = folder / f"{Path(name).stem} ({asset_id[:8]}){Path(name).suffix}"
        partial = folder / f".{asset_id}.part"
        set_import(asset_id, status="copying", name=name)
        try:
            with immich("GET", f"/assets/{asset_id}/original", stream=True, timeout=120) as r:
                with open(partial, "wb") as out:
                    for chunk in r.iter_content(1024 * 1024):
                        out.write(chunk)
            partial.replace(target)
        finally:
            partial.unlink(missing_ok=True)
        return target

    def wait_for_jellyfin(target):
        jellyfin_path = library()["Locations"][0].rstrip("/") + "/" + str(target.relative_to(IMPORT_ROOT))
        jf("POST", "/Library/Refresh")
        for _ in range(120):
            for v in library_videos():
                if v.get("Path") == jellyfin_path:
                    return v["Id"]
            time.sleep(10)
        raise RuntimeError("Copied, but Jellyfin hasn't picked it up yet")

    def import_worker():
        while True:
            asset_id = jobs.get()
            try:
                row = import_rows().get(asset_id)
                if row is None:
                    continue  # unapproved while it was waiting
                # After a restart the file may already be here; don't copy it twice.
                copied = Path(row["path"]) if row.get("path") else None
                target = copied if copied and copied.exists() else copy_from_immich(asset_id)
                set_import(asset_id, status="scanning", path=str(target), error=None)
                video_id = wait_for_jellyfin(target)
                set_tags(video_id, add=[KIDS_TAG])
                set_import(asset_id, status="done")
            except Exception as exc:
                print(f"[ClearFin] Immich copy of {asset_id} failed: {exc}", flush=True)
                set_import(asset_id, status="error", error=str(exc)[:200])

    def check_names():
        """
        Put back any collection the movie lookup renamed. Its lookup can finish
        after the collection is locked, so this is checked again and again.
        """
        try:
            with get_db() as conn:
                typed = {r["box_id"]: r["name"] for r in conn.execute("SELECT * FROM collection_names")}
            user = admin_id()
            for box in collections():
                name = typed.get(box["Id"])
                if box["Name"] == name:
                    continue
                item = jf("GET", f"/Users/{user}/Items/{box['Id']}")
                if not name:
                    # The folder still carries what was first typed.
                    folder = (item.get("Path") or "").rstrip("/").rsplit("/", 1)[-1].removesuffix(" [boxset]")
                    name = folder if item.get("ProviderIds") and folder else item["Name"]
                keep_as_typed(box["Id"], name)
                print(f"[ClearFin] collection name kept as {name!r}", flush=True)
        except Exception as exc:
            print(f"[ClearFin] collection name check: {exc}", flush=True)

    start_face_scan = faces.register(
        bp, get_db=get_db, jf=jf, library_videos=library_videos, same_clip=same_clip, is_special=is_special,
        hidden_tag=HIDDEN_TAG, collections=collections, make_collection=make_collection,
        rename_collection=keep_as_typed, fail=fail)

    compute_groups, start_grouping = groups.register(
        bp, get_db=get_db, jf=jf, library_videos=library_videos, same_clip=same_clip, collections=collections,
        admin_id=admin_id, set_tags=set_tags, immich=immich, approved_paths=approved_paths, fail=fail)

    def tag_for_kids():
        """Everything in home videos is for the kids, however it got there."""
        while True:
            check_names()
            try:
                for v in library_videos():
                    if KIDS_TAG not in (v.get("Tags") or []):
                        set_tags(v["Id"], add=[KIDS_TAG])
            except Exception as exc:
                print(f"[ClearFin] tagging for the kids: {exc}", flush=True)
            time.sleep(120)

    def start():
        threading.Thread(target=tag_for_kids, daemon=True).start()
        start_grouping()
        start_face_scan()
        # Anything cut off by a restart goes back in line.
        for asset_id, row in import_rows().items():
            if row["status"] in ("waiting", "copying", "scanning"):
                jobs.put(asset_id)
        threading.Thread(target=import_worker, daemon=True).start()

    bp.start = start
    return bp
