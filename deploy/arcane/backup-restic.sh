#!/usr/bin/env bash
# backup-restic.sh - daily restic backup of the mailflare deployment:
#   - the consistent SQLite snapshot (WORK_DIR/db-snapshot.sqlite, taken here),
#   - the blobs directory inside the mailflare-data volume,
#   - docker-compose.yml and .env.docker (the restic repo is encrypted),
# excluding the rescue folder. Then restic forget with the keep policy.
set -euo pipefail

BASE_DIR="${MFL_BASE_DIR:-/srv/mailflare}"
VOLUME="${MFL_VOLUME:-mailflare-data}"
WORK_DIR="${MFL_WORK_DIR:-$BASE_DIR/backup}"
ENV_FILE="${MFL_BACKUP_ENV:-$BASE_DIR/backup.env}"
SNAPSHOT="$WORK_DIR/db-snapshot.sqlite"

DRY_RUN=0
RUN_CHECK=0
SKIP_FORGET=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --check) RUN_CHECK=1 ;;
    --skip-forget) SKIP_FORGET=1 ;;
    -h|--help)
      cat <<EOF
Usage: backup-restic.sh [--dry-run] [--check] [--skip-forget]

Reads $ENV_FILE (must define RESTIC_REPOSITORY, AWS_ACCESS_KEY_ID,
AWS_SECRET_ACCESS_KEY and RESTIC_PASSWORD_FILE pointing at a file inside
$BASE_DIR, e.g. $BASE_DIR/backup-password) and backs up:
  - $WORK_DIR (the consistent SQLite snapshot, taken fresh here)
  - the blobs directory of the mailflare-data volume
  - docker-compose.yml and .env.docker
excluding rescue/, logs/ and bin/. Repo is encrypted, so .env.docker is safe
to include. Runs restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6.

Options:
  --dry-run     pass --dry-run to restic; nothing is written
  --check       run restic check after the backup (weekly job)
  --skip-forget skip the forget/prune step

Environment overrides: MFL_BASE_DIR, MFL_VOLUME, MFL_WORK_DIR, MFL_BACKUP_ENV.
EOF
      exit 0 ;;
    *) echo "unknown argument: $arg (see --help)" >&2; exit 2 ;;
  esac
done

log() { printf '%s backup-restic: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

[ -f "$ENV_FILE" ] || die "$ENV_FILE not found (run install.sh or create it first)"
# Load RESTIC_* and AWS_* into the environment without printing anything.
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a
: "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY must be set in $ENV_FILE}"
: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID must be set in $ENV_FILE}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY must be set in $ENV_FILE}"
: "${RESTIC_PASSWORD_FILE:?RESTIC_PASSWORD_FILE must be set in $ENV_FILE}"

# The database snapshot is a prerequisite: take a fresh consistent copy.
mkdir -p "$WORK_DIR"
snapshot_mode="preset"
if [ -n "${MFL_PRESET_SNAPSHOT:-}" ]; then
  SNAPSHOT="${MFL_PRESET_SNAPSHOT}"
  [ -f "$SNAPSHOT" ] || die "preset snapshot $SNAPSHOT not found"
elif command -v docker >/dev/null 2>&1 && docker image inspect "mailflare:local" >/dev/null 2>&1; then
  log "taking consistent SQLite snapshot with mailflare:local (better-sqlite3 backup API)"
  if ! docker run --rm \
      -v "$VOLUME:/data:ro" \
      -v "$WORK_DIR:/backup" \
      -e "SNAP=/backup/db-snapshot.sqlite" \
      mailflare:local node -e '
        const db = require("better-sqlite3")("/data/mailflare.sqlite", { readonly: true });
        db.backup(process.env.SNAP).then(
          () => { console.error("snapshot ok"); process.exit(0); },
          (err) => { console.error(err.message); process.exit(5); }
        );
      ' 1>&2; then
    die "SQLite snapshot failed; backup aborted"
  fi
  snapshot_mode="fresh"
else
  [ -f "$SNAPSHOT" ] || die "no docker mailflare image and no existing snapshot; run orphan-check.sh once first"
  log "no docker mailflare image, reusing existing snapshot $SNAPSHOT"
fi
log "snapshot mode: $snapshot_mode ($SNAPSHOT)"

# Paths to back up, host side. The blobs live inside the volume; when restic
# runs through docker the volume itself is mounted read-only.
run_restic() {
  # $@ = restic arguments. Prefer the restic/restic image; fall back to a binary.
  if command -v restic >/dev/null 2>&1; then
    log "using restic binary on PATH"
    restic "$@"
  elif command -v docker >/dev/null 2>&1 && docker image inspect restic/restic >/dev/null 2>&1; then
    log "using restic/restic image"
    docker run --rm \
      --env-file "$ENV_FILE" \
      -e "RESTIC_PASSWORD_FILE=/source/$(basename "$RESTIC_PASSWORD_FILE")" \
      -v "$BASE_DIR:/source:ro" \
      -v "$VOLUME:/volume:ro" \
      restic/restic "$@"
  elif command -v docker >/dev/null 2>&1; then
    log "restic binary not found, pulling restic/restic once"
    docker pull restic/restic >/dev/null 2>&1 || die "cannot pull restic/restic"
    docker run --rm \
      --env-file "$ENV_FILE" \
      -e "RESTIC_PASSWORD_FILE=/source/$(basename "$RESTIC_PASSWORD_FILE")" \
      -v "$BASE_DIR:/source:ro" \
      -v "$VOLUME:/volume:ro" \
      restic/restic "$@"
  else
    die "no restic binary on PATH and no docker"
  fi
}

# RESTIC_PASSWORD_FILE must live inside BASE_DIR: as a host binary restic reads
# it directly; in docker mode the file is remapped to /source/<basename>.
if [[ "$RESTIC_PASSWORD_FILE" != "$BASE_DIR"/* ]]; then
  die "RESTIC_PASSWORD_FILE must be an absolute path inside $BASE_DIR (e.g. $BASE_DIR/backup-password)"
fi
[ -r "$RESTIC_PASSWORD_FILE" ] || die "RESTIC_PASSWORD_FILE $RESTIC_PASSWORD_FILE is not readable"

dryrun_flag=()
if [ "$DRY_RUN" -eq 1 ]; then dryrun_flag=( --dry-run ); fi

if command -v restic >/dev/null 2>&1; then
  # Host binary: host paths. Include the blobs only if the mountpoint is readable.
  mp="$(docker volume inspect -f '{{ .Mountpoint }}' "$VOLUME" 2>/dev/null || true)"
  if [ -n "$mp" ] && [ -r "$mp/blobs" ]; then
    backup_paths=( "$SNAPSHOT" "$BASE_DIR/docker-compose.yml" "$BASE_DIR/.env.docker" "$mp/blobs" )
  else
    backup_paths=( "$SNAPSHOT" "$BASE_DIR/docker-compose.yml" "$BASE_DIR/.env.docker" )
    log "WARNING: volume blobs not readable by the host binary, run the docker path for blob coverage"
  fi
  exclude_args=( --exclude "$BASE_DIR/rescue" --exclude "$BASE_DIR/logs" --exclude "$BASE_DIR/bin" )
  log "host restic mode; blobs mountpoint: ${mp:-unavailable}"
else
  # Docker path: everything under /source (BASE_DIR) plus /volume/blobs.
  backup_paths=( "/source/backup/db-snapshot.sqlite" "/source/docker-compose.yml" "/source/.env.docker" "/volume/blobs" )
  exclude_args=( --exclude /source/rescue --exclude /source/logs --exclude /source/bin )
  log "docker restic mode (BASE_DIR mounted at /source, volume at /volume)"
fi

log "starting restic backup of: ${backup_paths[*]}"
run_restic backup \
  "${dryrun_flag[@]}" \
  "${exclude_args[@]}" \
  "${backup_paths[@]}"
log "restic backup finished"

if [ "$SKIP_FORGET" -eq 0 ]; then
  log "running restic forget (keep-daily 7, keep-weekly 4, keep-monthly 6)"
  run_restic forget "${dryrun_flag[@]}" --keep-daily 7 --keep-weekly 4 --keep-monthly 6
  log "restic forget finished"
fi

if [ "$RUN_CHECK" -eq 1 ]; then
  log "running restic check"
  run_restic check
  log "restic check finished"
fi
