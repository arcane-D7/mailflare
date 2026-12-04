#!/usr/bin/env bash
# orphan-check.sh - report (and optionally fail on) data the app may lose:
#   1. raw inbound files under blobs/inbound/ whose key has no row in
#      messages.rawR2Key (the app sweep deletes those older than 24h at 02:00 UTC);
#   2. outbound_jobs rows stuck as queued with scheduled_at in the past.
# A consistent SQLite snapshot is taken first (never a plain file copy: WAL mode).
set -euo pipefail

BASE_DIR="${MFL_BASE_DIR:-/srv/mailflare}"
VOLUME="${MFL_VOLUME:-mailflare-data}"
WORK_DIR="${MFL_WORK_DIR:-$BASE_DIR/backup}"
IMAGE_HINT="${MFL_IMAGE:-}"
SNAPSHOT="$WORK_DIR/db-snapshot.sqlite"
FILE_LIST="$WORK_DIR/inbound-files.txt"

# Test overrides: with both set, skip docker entirely and analyse what is given.
PRESET_SNAPSHOT="${MFL_PRESET_SNAPSHOT:-}"
PRESET_FILES_LIST="${MFL_PRESET_FILES_LIST:-}"

DRY_RUN=0
FAIL_ON_ORPHANS=0
JSON=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --fail-on-orphans) FAIL_ON_ORPHANS=1 ;;
    --json) JSON=1 ;;
    -h|--help)
      cat <<EOF
Usage: orphan-check.sh [--dry-run] [--fail-on-orphans] [--json]

Takes a consistent copy of the live SQLite database (docker run with the
mailflare image and the better-sqlite3 backup API, or a host fallback with
sqlite3/.backup), then with python3 counts:
  - files under blobs/inbound/ whose key has no row in messages.rawR2Key
    (only keys under inbound/ are swept; every referenced key is kept);
  - outbound_jobs rows with status queued and scheduled_at in the past.

Options:
  --dry-run          reuse the previous snapshot and file list, take nothing
  --fail-on-orphans  exit 1 when any count is above 0 (for cron alerting)
  --json             print one JSON object instead of human-readable text

Environment overrides: MFL_BASE_DIR, MFL_VOLUME, MFL_WORK_DIR, MFL_IMAGE.
Test overrides: MFL_PRESET_SNAPSHOT, MFL_PRESET_FILES_LIST (skip docker).
EOF
      exit 0 ;;
    *) echo "unknown argument: $arg (see --help)" >&2; exit 2 ;;
  esac
done

log() { printf '%s orphan-check: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

mkdir -p "$WORK_DIR"

# ---------------------------------------------------------------------------
# Step 1: consistent SQLite snapshot into WORK_DIR/db-snapshot.sqlite.
# ---------------------------------------------------------------------------
if [ -n "$PRESET_SNAPSHOT" ]; then
  SNAPSHOT="$PRESET_SNAPSHOT"
  [ -f "$SNAPSHOT" ] || die "preset snapshot $SNAPSHOT not found"
  log "using preset snapshot $SNAPSHOT"
elif [ "$DRY_RUN" -eq 1 ] && [ -f "$SNAPSHOT" ]; then
  log "dry-run: reusing existing snapshot $SNAPSHOT"
else
  # Preferred: the app image itself, better-sqlite3 backup API (online, consistent).
  image="${IMAGE_HINT:-}"
  if [ -z "$image" ] || ! docker image inspect "$image" >/dev/null 2>&1; then
    compose_image="$(awk '/^[[:space:]]*image:[[:space:]]*/ { sub(/^[[:space:]]*image:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' "$BASE_DIR/docker-compose.yml" 2>/dev/null || true)"
    for image in "$compose_image" "mailflare:local"; do
      if [ -n "$image" ] && docker image inspect "$image" >/dev/null 2>&1; then break; fi
      image=""
    done
  fi

  take_snapshot_container() {
    # $1 = image; mounts the volume read-only and WORK_DIR, runs the backup API.
    docker run --rm \
      -v "$VOLUME:/data:ro" \
      -v "$WORK_DIR:/backup" \
      -e "SNAP=/backup/db-snapshot.sqlite" \
      "$1" node -e '
        const db = require("better-sqlite3")("/data/mailflare.sqlite", { readonly: true });
        db.backup(process.env.SNAP).then(
          () => { console.error("snapshot ok"); process.exit(0); },
          (err) => { console.error(err.message); process.exit(5); }
        );
      ' 1>&2
  }

  take_snapshot_host() {
    # Fallback: copy db+wal+shm out with sudo, then a consistent .backup from the copy.
    local mp tmp
    mp="$(docker volume inspect -f '{{ .Mountpoint }}' "$VOLUME")"
    [ -n "$mp" ] || return 6
    tmp="$WORK_DIR/.raw-copy"
    sudo mkdir -p "$tmp"
    sudo cp -p "$mp/mailflare.sqlite" "$tmp/" 2>/dev/null || return 6
    sudo cp -p "$mp/mailflare.sqlite-wal" "$tmp/" 2>/dev/null || true
    sudo cp -p "$mp/mailflare.sqlite-shm" "$tmp/" 2>/dev/null || true
    sudo chmod -R a+rX "$tmp"
    if command -v sqlite3 >/dev/null 2>&1; then
      sqlite3 "$tmp/mailflare.sqlite" ".backup '$SNAPSHOT'"
    else
      python3 - "$tmp/mailflare.sqlite" "$SNAPSHOT" <<'PY'
import sqlite3, sys
src = sqlite3.connect(sys.argv[1])
dst = sqlite3.connect(sys.argv[2])
src.backup(dst)
dst.close()
src.close()
print("snapshot ok", file=sys.stderr)
PY
    fi
    rm -rf "$tmp"
  }

  if [ -n "$image" ]; then
    log "taking consistent SQLite snapshot with image $image (better-sqlite3 backup API)"
    if ! take_snapshot_container "$image"; then
      log "node snapshot failed, trying host copy + sqlite3/.backup fallback"
      take_snapshot_host || die "all snapshot methods failed"
    fi
  else
    log "no mailflare image on host, using host copy + .backup fallback"
    take_snapshot_host || die "host snapshot failed; set MFL_IMAGE to the app image and retry"
  fi
  [ -s "$SNAPSHOT" ] || die "snapshot is empty"
  log "snapshot written to $SNAPSHOT"
fi

# ---------------------------------------------------------------------------
# Step 2: list inbound keys (relative path + epoch mtime) from the volume.
# ---------------------------------------------------------------------------
if [ -n "$PRESET_FILES_LIST" ]; then
  FILE_LIST="$PRESET_FILES_LIST"
  [ -f "$FILE_LIST" ] || die "preset file list $FILE_LIST not found"
  log "using preset file list $FILE_LIST"
elif [ "$DRY_RUN" -eq 1 ] && [ -f "$FILE_LIST" ]; then
  log "dry-run: reusing existing file list $FILE_LIST"
else
  # Mounting WORK_DIR also at /out: output goes to disk, not stdout. Prefer the app
  # image (already present, right architecture); alpine only as a fallback.
  list_image="${image:-}"
  if [ -z "$list_image" ] || ! docker image inspect "$list_image" >/dev/null 2>&1; then
    list_image="alpine"
  fi
  # A fresh volume has no blobs/inbound directory until the first raw arrives: that is zero files, not an error.
  if ! docker run --rm --user 0:0 \
      -v "$VOLUME:/data:ro" \
      -v "$WORK_DIR:/out" \
      "$list_image" sh -c '
        if [ ! -d /data/blobs/inbound ]; then : > /out/inbound-files.txt; exit 0; fi
        cd /data/blobs/inbound || exit 3
        find . -type f | sed "s|^\./||" | while IFS= read -r p; do
          printf "%s %s\n" "$(stat -c %Y "$p" 2>/dev/null || echo 0)" "$p"
        done > /out/inbound-files.txt
      ' 1>&2; then
    die "listing inbound files failed (pull alpine once: docker pull alpine)"
  fi
  log "inbound file list written to $FILE_LIST"
fi

# ---------------------------------------------------------------------------
# Step 3: analysis with python3 on the host.
# ---------------------------------------------------------------------------
analysis="$(python3 - "$SNAPSHOT" "$FILE_LIST" <<'PY'
import json, sqlite3, sys, time

snapshot, file_list = sys.argv[1], sys.argv[2]
now_ms = int(time.time() * 1000)
DAY_MS = 24 * 60 * 60 * 1000

referenced = set()
stuck = 0
con = sqlite3.connect("file:" + snapshot + "?mode=ro", uri=True)
try:
    for (key,) in con.execute("SELECT raw_r2_key FROM messages WHERE raw_r2_key IS NOT NULL"):
        referenced.add(key)
    for (sched,) in con.execute(
        "SELECT scheduled_at FROM outbound_jobs WHERE status = 'queued' AND scheduled_at IS NOT NULL"
    ):
        if sched is None:
            continue
        # Drizzle stores timestamps as integers; normalize seconds and milliseconds.
        ms = int(sched) if abs(int(sched)) > 10**12 else int(sched) * 1000
        if ms <= now_ms:
            stuck += 1
finally:
    con.close()

orphans = []
orphans_old = 0
with open(file_list, encoding="utf-8", errors="replace") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        mtime_s, _, rel = line.partition(" ")
        rel = rel.strip()
        if not rel:
            continue
        key = "inbound/" + rel
        # The file bucket keeps a <key>.meta.json sidecar next to every object; only objects count.
        if rel.endswith(".meta.json"):
            continue
        if key in referenced:
            continue
        orphans.append(key)
        try:
            if now_ms - int(mtime_s) * 1000 > DAY_MS:
                orphans_old += 1
        except (ValueError, TypeError):
            pass

print(json.dumps({
    "orphans_total": len(orphans),
    "orphans_old": orphans_old,
    "orphans_sample": orphans[:20],
    "outbound_stuck": stuck,
    "generated_at_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}))
PY
)"

if [ "$JSON" -eq 1 ]; then
  printf '%s\n' "$analysis"
else
  log "$(printf '%s' "$analysis" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print("orphan raw inbound keys (no messages.rawR2Key row): %d (older than 24h: %d)" % (d["orphans_total"], d["orphans_old"]))
print("outbound_jobs stuck queued with scheduled_at in the past: %d" % d["outbound_stuck"])
for k in d["orphans_sample"]:
    print("orphan: " + k)
')"
fi

if [ "$FAIL_ON_ORPHANS" -eq 1 ]; then
  printf '%s' "$analysis" | python3 -c '
import json, sys
d = json.load(sys.stdin)
bad = d["orphans_total"] > 0 or d["outbound_stuck"] > 0
sys.exit(1 if bad else 0)
'
fi
