#!/usr/bin/env bash
# install.sh - install the ops kit on the mailflare VM host, idempotently:
#   - copy the scripts to $BASE_DIR/bin/
#   - create rescue/, backup/, logs/
#   - write /etc/cron.d/mailflare with the schedules
#   - create backup.env from a template (placeholders) if missing, chmod 600
#   - create backup-password (openssl rand -base64 48) if missing, chmod 600
set -euo pipefail

BASE_DIR="${MFL_BASE_DIR:-/srv/mailflare}"
BIN_DIR="$BASE_DIR/bin"
LOG_DIR="$BASE_DIR/logs"
CRON_FILE="${MFL_CRON_FILE:-/etc/cron.d/mailflare}"
BACKUP_ENV="$BASE_DIR/backup.env"
BACKUP_PASSWORD="$BASE_DIR/backup-password"
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPTS=( rescue-raws.sh orphan-check.sh backup-restic.sh update.sh )

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      cat <<EOF
Usage: install.sh [--dry-run]

Idempotent install of the mailflare ops kit:
  - copies the scripts to $BIN_DIR
  - creates $BASE_DIR/rescue, $BASE_DIR/backup, $LOG_DIR
  - writes $CRON_FILE (SHELL/PATH set, MAILTO empty):
      rescue-raws.sh         01:30
      orphan-check.sh --fail-on-orphans  01:45, log to $LOG_DIR/orphan.log
      backup-restic.sh       03:10, log to $LOG_DIR/backup.log
      backup-restic.sh --check  Sunday 04:00
    All schedules are in the host timezone (printed at install time).
  - creates $BACKUP_ENV from a template with placeholders if missing (chmod 600)
  - creates $BACKUP_PASSWORD with openssl if missing (chmod 600)
Safe to run again.

Environment overrides: MFL_BASE_DIR.
EOF
      exit 0 ;;
    *) echo "unknown argument: $arg (see --help)" >&2; exit 2 ;;
  esac
done

log() { printf '%s install: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

host_tz="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo unknown)"
log "host timezone: $host_tz"

if [ "$DRY_RUN" -eq 1 ]; then
  log "dry-run: would copy ${SCRIPTS[*]} to $BIN_DIR"
  log "dry-run: would create $BASE_DIR/rescue $BASE_DIR/backup $LOG_DIR"
  log "dry-run: would write $CRON_FILE"
  [ -f "$BACKUP_ENV" ] || log "dry-run: would create $BACKUP_ENV from the template (chmod 600)"
  [ -f "$BACKUP_PASSWORD" ] || log "dry-run: would create $BACKUP_PASSWORD with openssl rand -base64 48 (chmod 600)"
  exit 0
fi

for s in "${SCRIPTS[@]}"; do
  [ -f "$HERE/$s" ] || die "$s not found next to install.sh"
done

mkdir -p "$BIN_DIR" "$BASE_DIR/rescue" "$BASE_DIR/backup" "$LOG_DIR"
log "created $BIN_DIR, $BASE_DIR/rescue, $BASE_DIR/backup, $LOG_DIR"

for s in "${SCRIPTS[@]}"; do
  cp "$HERE/$s" "$BIN_DIR/$s"
  chmod 750 "$BIN_DIR/$s"
  log "installed $BIN_DIR/$s"
done

# ---------------------------------------------------------------------------
# Cron: schedules are read by cron in the host timezone (printed above).
# ---------------------------------------------------------------------------
cron_body="# /etc/cron.d/mailflare
# Schedules are in the host timezone: $host_tz. Adjust if it is not UTC and the
# times below (chosen around the 02:00 UTC app sweep and 03:10 backup window)
# must shift.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
MAILTO=\"\"
# rescue raw inbound mail older than 12h before the 02:00 sweep; prune rescue
30 1 * * * root $BIN_DIR/rescue-raws.sh >> $LOG_DIR/rescue.log 2>&1
# orphan alerting: exits 1 (logged) when orphans or stuck outbound jobs exist
45 1 * * * root $BIN_DIR/orphan-check.sh --fail-on-orphans >> $LOG_DIR/orphan.log 2>&1
# daily restic backup after the app's own 02:00 backup job
10 3 * * * root $BIN_DIR/backup-restic.sh >> $LOG_DIR/backup.log 2>&1
# weekly restic consistency check, Sunday 04:00
0 4 * * 0 root $BIN_DIR/backup-restic.sh --check >> $LOG_DIR/backup-check.log 2>&1
"
cron_parent="$(dirname "$CRON_FILE")"
mkdir -p "$cron_parent" 2>/dev/null || true
if [ -w "$cron_parent" ]; then
  printf '%s' "$cron_body" > "$CRON_FILE"
  chmod 644 "$CRON_FILE"
  log "wrote $CRON_FILE"
elif command -v sudo >/dev/null 2>&1; then
  printf '%s' "$cron_body" | sudo tee "$CRON_FILE" >/dev/null
  sudo chmod 644 "$CRON_FILE"
  log "wrote $CRON_FILE (via sudo)"
else
  die "cannot write $CRON_FILE: run install.sh as root (sudo) or set MFL_CRON_FILE"
fi

# ---------------------------------------------------------------------------
# backup.env template with placeholders; never printed, never overwritten.
# ---------------------------------------------------------------------------
if [ ! -f "$BACKUP_ENV" ]; then
  cat > "$BACKUP_ENV" <<'EOF'
# restic configuration for backup-restic.sh. Fill every placeholder, then keep
# this file at chmod 600. It is included in the (encrypted) restic repo itself.
# R2 example: s3:https://<cloudflare-account-id>.r2.cloudflarestorage.com/mailflare-backups
RESTIC_REPOSITORY=<replace-with-repository, e.g. s3:https://ACCOUNT.r2.cloudflarestorage.com/mailflare-backups>
AWS_ACCESS_KEY_ID=<replace-with-r2-access-key-id>
AWS_SECRET_ACCESS_KEY=<replace-with-r2-secret-access-key>
# Points at the password file created by install.sh; do not lose it: the repo
# is unreadable without it.
RESTIC_PASSWORD_FILE=/srv/mailflare/backup-password
EOF
  chmod 600 "$BACKUP_ENV"
  log "created $BACKUP_ENV from the template (fill the placeholders)"
else
  log "$BACKUP_ENV already exists, leaving it untouched"
fi

if [ ! -f "$BACKUP_PASSWORD" ]; then
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 48 > "$BACKUP_PASSWORD"
  else
    die "openssl not found; create $BACKUP_PASSWORD by hand (one random line)"
  fi
  chmod 600 "$BACKUP_PASSWORD"
  log "created $BACKUP_PASSWORD (chmod 600); store a copy outside this VM"
else
  log "$BACKUP_PASSWORD already exists, leaving it untouched"
fi

log "install complete; edit $BACKUP_ENV placeholders, then the kit is live"
