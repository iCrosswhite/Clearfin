#!/bin/bash
# Move Jellyfin + clearfin-web from the Pi to the NAS. Run from the Mac.
#   nas/cutover.sh check      read-only: is it safe to start? (nothing is changed)
#   nas/cutover.sh run        do the cutover
#   nas/cutover.sh rollback   stop the NAS copies and start the Pi's again
# Nothing on the Pi is ever deleted: its containers are only stopped, its data left alone.
set -euo pipefail

PI=michaelcrosswhite@10.0.4.44
NAS=Michael@10.0.4.71
PI_JF=http://10.0.4.44:8096
NAS_JF=http://10.0.4.71:8096
PI_CF=http://10.0.4.44:8099
NAS_CF=http://10.0.4.71:8099
OUT=$HOME/Developer/Clearfin-backups/cutover-$(date +%Y%m%d-%H%M)
step() { printf '\n== %s\n' "$*"; }
die()  { echo "STOP: $*" >&2; exit 1; }

pi_key() { ssh "$PI" "grep '^JELLYFIN_API_KEY=' ~/clearfin-web/.env | cut -d= -f2-"; }

playing_now() {   # prints what is playing on the Pi's Jellyfin (empty = nothing)
  local key; key=$(pi_key)
  curl -fsS "$PI_JF/Sessions?api_key=$key" | python3 -c "
import sys,json
for s in json.load(sys.stdin):
    n=s.get('NowPlayingItem')
    if n: print(s.get('DeviceName'),'-',n.get('Name'))"
}

busy_work() {     # builds/scans running on the Clearfin server (empty = idle)
  curl -fsS "$PI_CF/api/queue" 2>/dev/null | python3 -c "
import sys,json
try: d=json.load(sys.stdin)
except Exception: sys.exit()
jobs=d if isinstance(d,list) else d.get('jobs',d.get('queue',[]))
for j in jobs or []:
    if isinstance(j,dict) and j.get('status')=='running': print(j.get('kind'), j.get('name'))" || true
}

preflight() {
  step "Preflight"
  ssh -o BatchMode=yes "$NAS" true || die "cannot SSH to the NAS"
  ssh -o BatchMode=yes "$PI" true  || die "cannot SSH to the Pi"
  local p; p=$(playing_now); [ -z "$p" ] || die "something is playing: $p"
  local b; b=$(busy_work);    [ -z "$b" ] || die "Clearfin is busy: $b"
  ssh "$NAS" 'docker image inspect jellyfin/jellyfin:10.11.11 >/dev/null && docker image inspect clearfin-web-clearfin-web >/dev/null' \
    || die "NAS images missing"
  ssh "$NAS" 'docker ps --format "{{.Names}}" | grep -qx jellyfin' && die "Jellyfin is already running on the NAS"
  echo "ok: nothing playing, nothing building, NAS ready"
}

if [ "${1:-}" = check ]; then preflight; exit 0; fi

if [ "${1:-}" = rollback ]; then
  step "Rollback: NAS off, Pi back on"
  ssh "$NAS" 'cd /volume1/docker/jellyfin && docker compose down; cd /volume1/docker/clearfin-web && docker compose down' || true
  ssh "$PI" 'docker start jellyfin clearfin-web-clearfin-web-1'
  echo "Pi is serving again. Point the apps back at 10.0.4.44 (Settings) if they already switched."
  exit 0
fi

[ "${1:-}" = run ] || die "usage: $0 check|run|rollback"
mkdir -p "$OUT"
preflight

step "1. Snapshot the Pi (Jellyfin item IDs, marks, database)"
KEY=$(pi_key)
curl -fsS "$PI_JF/Items?Recursive=true&IncludeItemTypes=Movie,Episode&Fields=Path&api_key=$KEY" \
  | python3 -c "
import sys,json
d=json.load(sys.stdin)['Items']
json.dump({i['Id']:i.get('Path','') for i in d}, open('$OUT/pi-items.json','w'))
print(len(d),'items')"
curl -fsS "$PI_CF/api/backup/marks" -o "$OUT/pi-marks.json"
curl -fsS "$PI_CF/api/backup/db"    -o "$OUT/pi-segments.sqlite"
python3 - "$OUT/pi-marks.json" <<'EOF'
import sys,json
d=json.load(open(sys.argv[1])); n=sum(len(i.get('segments',[])) for i in d['items'])
print(len(d['items']),'items with marks,',n,'segments')
EOF

step "2. Catch up the library copy (anything added since the big copy)"
ssh "$PI" 'for d in Movies TVShows HomeMovies; do rsync -rlt --info=stats0 /mnt/media/$d/ rsync://10.0.4.71:8730/media/$d/; done'

step "3. Stop the Pi's Jellyfin and Clearfin (stopped, not deleted)"
ssh "$PI" 'docker stop clearfin-web-clearfin-web-1 jellyfin'

step "4. Copy Jellyfin's config and database to the NAS (keeps every item ID)"
ssh "$PI" 'tar -C ~/docker/jellyfin/config -cf - .' | ssh "$NAS" 'rm -rf /volume1/docker/jellyfin/config && mkdir -p /volume1/docker/jellyfin/config && tar -C /volume1/docker/jellyfin/config -xf - 2>/dev/null'
ssh "$NAS" 'du -sh /volume1/docker/jellyfin/config'

step "5. Copy Clearfin's data (segments.db, push key, backups; not the old orphaned copy)"
ssh "$PI" 'docker run --rm --entrypoint tar -v clearfin-web_clearfin-data:/data clearfin-web-clearfin-web:latest -C /data --exclude=./filtered -cf - .' \
  | ssh "$NAS" 'mkdir -p /volume1/docker/clearfin-web/data && tar -C /volume1/docker/clearfin-web/data -xf - 2>/dev/null'
ssh "$NAS" 'ls -la /volume1/docker/clearfin-web/data'

step "6. Start both on the NAS"
ssh "$NAS" 'cd /volume1/docker/jellyfin && docker compose up -d && cd /volume1/docker/clearfin-web && docker compose up -d'
printf 'waiting for Jellyfin'; for i in $(seq 1 90); do curl -fsS "$NAS_JF/System/Info/Public" >/dev/null 2>&1 && break; printf .; sleep 2; done; echo
curl -fsS "$NAS_JF/System/Info/Public" | python3 -c "import sys,json;d=json.load(sys.stdin);print('Jellyfin',d['Version'],'-',d['ServerName'])"

step "7. Verify"
sleep 20   # let Jellyfin finish loading its library
FAIL=0
curl -fsS "$NAS_JF/Items?Recursive=true&IncludeItemTypes=Movie,Episode&Fields=Path&api_key=$KEY" | python3 - "$OUT/pi-items.json" <<'EOF' || FAIL=1
import sys,json
pi=json.load(open(sys.argv[1])); nas={i['Id']:i.get('Path','') for i in json.load(sys.stdin)['Items']}
missing=[k for k in pi if k not in nas]; extra=[k for k in nas if k not in pi]
print(f"item IDs: Pi {len(pi)}, NAS {len(nas)}, missing on NAS {len(missing)}, new on NAS {len(extra)}")
for k in missing[:10]: print('  missing:',pi[k])
sys.exit(1 if missing else 0)
EOF
curl -fsS "$NAS_CF/api/backup/marks" -o "$OUT/nas-marks.json" || FAIL=1
python3 - "$OUT/pi-marks.json" "$OUT/nas-marks.json" <<'EOF' || FAIL=1
import sys,json
def stats(p):
    d=json.load(open(p)); return (len(d['items']), sum(len(i.get('segments',[])) for i in d['items']))
a,b=stats(sys.argv[1]),stats(sys.argv[2])
print("marks (items, segments): Pi",a,"NAS",b)
sys.exit(0 if a==b else 1)
EOF
curl -fsS "$NAS_CF/api/control/stalls" >/dev/null && echo "Clearfin API answers" || FAIL=1
ssh "$NAS" 'ls /volume1/media/ClearFinFiltered | head -3; docker logs --tail 3 jellyfin 2>&1 | tail -3'

step "8. Restart the Mac scan worker so it uses the NAS"
launchctl kickstart -k "gui/$(id -u)/com.clearfin.worker" 2>&1 || echo "(restart the worker by hand if it did not start)"

if [ "$FAIL" = 0 ]; then
  echo; echo "CUTOVER OK. Pi containers are stopped (not deleted); '$0 rollback' brings the Pi back."
else
  echo; echo "A CHECK FAILED - read above. '$0 rollback' brings the Pi back."
  exit 1
fi
