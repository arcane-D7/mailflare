#!/usr/bin/env bash
# update.sh IMAGE_REF - safe Mailflare image update:
#   pre-checks (orphan-check, disk space, container health) -> restic backup ->
#   record current image -> rewrite the compose image line -> compose pull/up ->
#   wait for docker health and the public /api/setup/status -> summary.
# Rollback is a separate invocation: update.sh --rollback restores the image
# recorded in previous-image.txt. No automatic data restore: restore steps are
# printed instead.
set -euo pipefail

BASE_DIR="${MFL_BASE_DIR:-/srv/mailflare}"
COMPOSE_FILE="${MFL_COMPOSE_FILE:-$BASE_DIR/docker-compose.yml}"
ENV_FILE="${MFL_ENV_FILE:-$BASE_DIR/.env.docker}"
PREVIOUS_FILE="${MFL_PREVIOUS_FILE:-$BASE_DIR/previous-image.txt}"
HEALTH_TIMEOUT="${MFL_HEALTH_TIMEOUT:-180}"
PUBLIC_URL="${MFL_PUBLIC_URL:-https://mail.mfreitas.dev}"
MIN_FREE_GB="${MFL_MIN_FREE_GB:-5}"

DRY_RUN=0
ROLLBACK=0
SKIP_BACKUP=0
IMAGE_REF=""
args=()
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --rollback) ROLLBACK=1 ;;
    --skip-backup) SKIP_BACKUP=1 ;;
    -h|--help)
      cat <<EOF
Usage: update.sh [options] IMAGE_REF
       update.sh --rollback [options]

Safely switch the mailflare image:
  1. pre-checks: orphan-check.sh, at least $MIN_FREE_GB GB free disk, container healthy
  2. restic backup (backup-restic.sh)
  3. record the current image reference in $PREVIOUS_FILE
  4. rewrite the image line in $COMPOSE_FILE (backup copy kept)
  5. docker compose pull && docker compose up -d
  6. wait up to $HEALTH_TIMEOUT s for docker health=healthy and $PUBLIC_URL/api/setup/status = 200

Rollback: update.sh --rollback restores the image reference from
$PREVIOUS_FILE and brings the stack up again. If data must be
restored, the script prints the restic restore instructions; it never
touches the database or blobs automatically.

Options:
  --dry-run      run every pre-check, print each step, change nothing
  --skip-backup  skip the restic backup (only when a backup was just taken)
  --rollback     roll back to the previous image reference
Environment overrides: MFL_BASE_DIR, MFL_COMPOSE_FILE, MFL_ENV_FILE,
MFL_PREVIOUS_FILE, MFL_HEALTH_TIMEOUT, MFL_PUBLIC_URL, MFL_MIN_FREE_GB.
EOF
      exit 0 ;;
    --*) echo "unknown argument: $arg (see --help)" >&2; exit 2 ;;
    *) args+=( "$arg" ) ;;
  esac
done
if [ "$ROLLBACK" -eq 0 ]; then
  [ "${#args[@]}" -eq 1 ] || { echo "exactly one IMAGE_REF required (see --help)" >&2; exit 2; }
  IMAGE_REF="${args[0]}"
fi

log() { printf '%s update: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
die() { log "ERROR: $*"; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"

compose() {
  docker compose -f "$COMPOSE_FILE" "$@"
}

current_image() {
  awk '/^[[:space:]]*image:[[:space:]]*/ { sub(/^[[:space:]]*image:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' "$COMPOSE_FILE"
}

set_image_line() {
  # $1 = new image reference; keeps a timestamped backup of the compose file.
  local new="$1" backup
  backup="$COMPOSE_FILE.bak.$(date -u +%Y%m%dT%H%M%SZ)"
  cp -p "$COMPOSE_FILE" "$backup"
  log "compose file backup: $backup"
  # GNU sed: only the first image line (the app service), never the tunnel sidecar image.
  sed -i "0,/^[[:space:]]*image:[[:space:]]*/s|^[[:space:]]*image:[[:space:]]*.*|\timage: $new|" "$COMPOSE_FILE"
  log "image line now: $(current_image)"
}

wait_healthy() {
  # Docker health up to HEALTH_TIMEOUT seconds.
  local waited=0 status
  while [ "$waited" -lt "$HEALTH_TIMEOUT" ]; do
    status="$(docker inspect -f '{{ if .State.Health }}{{ .State.Health.Status }}{{ else }}no-healthcheck{{ end }}' "$(compose ps -q mailflare 2>/dev/null)" 2>/dev/null || echo unknown)"
    log "docker health: $status (${waited}s/${HEALTH_TIMEOUT}s)"
    [ "$status" = "healthy" ] && return 0
    sleep 10
    waited=$((waited + 10))
  done
  return 1
}

check_public_status() {
  # The public health path must answer 200 through the tunnel. curl prints
  # 000 itself when the request never completes; its exit code is ignored so
  # a valid code is never concatenated with a fallback value.
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$PUBLIC_URL/api/setup/status" 2>/dev/null || true)"
  log "public $PUBLIC_URL/api/setup/status -> HTTP $code"
  [ "$code" = "200" ]
}

restore_instructions() {
  cat <<EOF
Data restore instructions (run only if data was damaged):
  1. find the snapshot: restic snapshots (repository from $BASE_DIR/backup.env)
  2. restore: restic restore latest --target /tmp/mailflare-restore
  3. stop the app: docker compose -f $COMPOSE_FILE stop mailflare
  4. copy the SQLite snapshot into the volume:
       docker run --rm -v mailflare-data:/data -v /tmp/mailflare-restore:/r alpine \\
         sh -c 'cp /r/srv/mailflare/backup/db-snapshot.sqlite /data/mailflare.sqlite && rm -f /data/mailflare.sqlite-wal /data/mailflare.sqlite-shm'
  5. start the app: docker compose -f $COMPOSE_FILE up -d
  6. raw inbound files rescued before the incident are in $BASE_DIR/rescue/<date>/
     and backups made by the app itself are in the volume under /data/blobs/backups/.
EOF
}

# ---------------------------------------------------------------------------
# Rollback mode: restore the previous image reference, bring the stack up.
# ---------------------------------------------------------------------------
if [ "$ROLLBACK" -eq 1 ]; then
  [ -s "$PREVIOUS_FILE" ] || die "$PREVIOUS_FILE is missing or empty; nothing to roll back to"
  prev="$(tail -n 1 "$PREVIOUS_FILE")"
  log "rollback: restoring image $prev"
  if [ "$DRY_RUN" -eq 1 ]; then
    log "dry-run: would rewrite $COMPOSE_FILE image line to $prev and run docker compose pull/up"
    exit 0
  fi
  set_image_line "$prev"
  log "docker compose pull"
  compose pull mailflare
  log "docker compose up -d"
  compose up -d
  if wait_healthy && check_public_status; then
    log "rollback complete and healthy"
  else
    log "rollback applied but health/public check failed"
  fi
  restore_instructions
  exit 0
fi

# ---------------------------------------------------------------------------
# Update mode.
# ---------------------------------------------------------------------------
[ -f "$COMPOSE_FILE" ] || die "$COMPOSE_FILE not found"
[ -f "$ENV_FILE" ] || die "$ENV_FILE not found"
cur="$(current_image)"
[ -n "$cur" ] || die "cannot read the current image line from $COMPOSE_FILE"
log "current image: $cur"
[ "$cur" != "$IMAGE_REF" ] || die "requested IMAGE_REF equals the current image"

# Pre-check 1: orphan state. Fails on a broken snapshot or on actual orphans.
log "pre-check: orphan-check"
if ! "$here/orphan-check.sh" --json > "$BASE_DIR/orphan-check.json" 2> "$BASE_DIR/orphan-check.err"; then
  cat "$BASE_DIR/orphan-check.err" >&2 || true
  die "orphan-check failed; resolve it before updating (see $BASE_DIR/orphan-check.err)"
fi
orphans="$(python3 -c 'import json; d=json.load(open("'"$BASE_DIR"'/orphan-check.json")); print(d["orphans_total"], d["outbound_stuck"])')"
log "pre-check: orphans=$orphans (total stuck)"
[ "${orphans%% *}" = "0" ] || die "orphan raw inbound files present; rescue them first (rescue-raws.sh)"
[ "${orphans##* }" = "0" ] || die "outbound_jobs stuck queued; investigate before updating"

# Pre-check 2: disk space.
free_gb="$(df -BG --output=avail "$BASE_DIR" 2>/dev/null | tail -n 1 | tr -dc '0-9')"
log "pre-check: $free_gb GB free on the $BASE_DIR filesystem (minimum $MIN_FREE_GB GB)"
[ -n "$free_gb" ] && [ "$free_gb" -ge "$MIN_FREE_GB" ] || die "less than $MIN_FREE_GB GB free"

# Pre-check 3: container healthy.
cid="$(compose ps -q mailflare 2>/dev/null || true)"
if [ -n "$cid" ]; then
  h="$(docker inspect -f '{{ if .State.Health }}{{ .State.Health.Status }}{{ else }}no-healthcheck{{ end }}' "$cid")"
  log "pre-check: container health: $h"
  [ "$h" = "healthy" ] || die "container is not healthy; fix it before updating"
else
  log "pre-check: container not running yet, continuing"
fi

# Step: restic backup.
if [ "$SKIP_BACKUP" -eq 1 ]; then
  log "backup skipped (--skip-backup)"
elif [ "$DRY_RUN" -eq 1 ]; then
  log "dry-run: would run $here/backup-restic.sh"
else
  log "running backup-restic.sh"
  "$here/backup-restic.sh"
fi

# Step: record the current image, rewrite the compose file, pull, up.
if [ "$DRY_RUN" -eq 1 ]; then
  log "dry-run: would record $cur in $PREVIOUS_FILE"
  log "dry-run: would rewrite the image line to $IMAGE_REF (with compose backup copy)"
  log "dry-run: would run: docker compose pull mailflare && docker compose up -d"
  log "dry-run: would wait ${HEALTH_TIMEOUT}s for docker health and $PUBLIC_URL/api/setup/status"
  exit 0
fi

echo "$cur" >> "$PREVIOUS_FILE"
chmod 600 "$PREVIOUS_FILE"
log "previous image recorded: $cur"
set_image_line "$IMAGE_REF"
log "docker compose pull"
compose pull mailflare || { log "pull failed; image line already rewritten, run: update.sh --rollback"; exit 1; }
log "docker compose up -d"
compose up -d

if ! wait_healthy; then
  log "container did not become healthy in ${HEALTH_TIMEOUT}s; rolling back"
  "$0" --rollback || true
  exit 1
fi
if ! check_public_status; then
  log "public endpoint did not return 200; rolling back"
  "$0" --rollback || true
  exit 1
fi

log "update summary:"
log "  image: $cur -> $IMAGE_REF"
log "  previous image saved in: $PREVIOUS_FILE"
log "  docker health: healthy"
log "  public endpoint: HTTP 200 at $PUBLIC_URL/api/setup/status"
log "  test a real receive and send through https://mail.mfreitas.dev before closing the window"
