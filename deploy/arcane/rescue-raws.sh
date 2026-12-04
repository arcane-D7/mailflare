#!/usr/bin/env bash
# rescue-raws.sh - copy raw inbound mail older than 12h out of the mailflare-data volume
# into /srv/mailflare/rescue/YYYY-MM-DD/ (UTC date), keeping the key name, so the
# 02:00 UTC orphan sweep can never destroy the only copy of an orphan raw.
# Retention: rescue folders older than 14 days are removed.
set -euo pipefail

BASE_DIR="${MFL_BASE_DIR:-/srv/mailflare}"
VOLUME="${MFL_VOLUME:-mailflare-data}"
BLOBS_DIR="${MFL_BLOBS_DIR:-}"          # override: read blobs from a host dir (tests, or when the mountpoint is known)
RESCUE_ROOT="${MFL_RESCUE_DIR:-$BASE_DIR/rescue}"
AGE_HOURS="${MFL_AGE_HOURS:-12}"
RETENTION_DAYS="${MFL_RETENTION_DAYS:-14}"
IMAGE_HINT="${MFL_IMAGE:-}"

DRY_RUN=0
FORCE_PULL=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --force-pull) FORCE_PULL=1 ;;
    -h|--help)
      cat <<EOF
Usage: rescue-raws.sh [--dry-run] [--force-pull]

Copies every file under blobs/inbound/ in the mailflare-data volume whose mtime is
older than ${AGE_HOURS} hours to ${RESCUE_ROOT}/<UTC date>/ keeping the key name.
Removes rescue folders older than ${RETENTION_DAYS} days.

Options:
  --dry-run      print what would happen, copy nothing, delete nothing
  --force-pull   pull alpine/busybox once even if the mailflare image is usable

Environment overrides (tests and unusual layouts):
  MFL_BASE_DIR, MFL_VOLUME, MFL_BLOBS_DIR, MFL_RESCUE_DIR, MFL_AGE_HOURS,
  MFL_RETENTION_DAYS, MFL_IMAGE
EOF
      exit 0 ;;
    *) echo "unknown argument: $arg (see --help)" >&2; exit 2 ;;
  esac
done

log() { printf '%s rescue-raws: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

date_utc="$(date -u +%F)"
dest="$RESCUE_ROOT/$date_utc"

# ---------------------------------------------------------------------------
# Retention: prune rescue folders older than RETENTION_DAYS.
# ---------------------------------------------------------------------------
if [ -d "$RESCUE_ROOT" ]; then
  old_folders="$(find "$RESCUE_ROOT" -mindepth 1 -maxdepth 1 -type d -mtime +"$RETENTION_DAYS" 2>/dev/null || true)"
  if [ -n "$old_folders" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      log "dry-run: would remove rescue folders older than $RETENTION_DAYS days:"
      printf '%s\n' "$old_folders" | while IFS= read -r f; do log "dry-run: rm -rf $f"; done
    else
      log "removing rescue folders older than $RETENTION_DAYS days"
      find "$RESCUE_ROOT" -mindepth 1 -maxdepth 1 -type d -mtime +"$RETENTION_DAYS" -exec rm -rf {} +
    fi
  fi
fi

if [ "$DRY_RUN" -eq 1 ]; then
  log "dry-run: would create $dest"
else
  mkdir -p "$dest"
fi

# find expression for "older than AGE_HOURS", POSIX-portable (minutes)
age_min=$((AGE_HOURS * 60))

copy_count=0

# ---------------------------------------------------------------------------
# Path A: blobs available on the host (MFL_BLOBS_DIR override).
# ---------------------------------------------------------------------------
if [ -n "$BLOBS_DIR" ]; then
  [ -d "$BLOBS_DIR/inbound" ] || die "MFL_BLOBS_DIR set but $BLOBS_DIR/inbound does not exist"
  log "copying from host dir $BLOBS_DIR/inbound (age > ${AGE_HOURS}h)"
  if [ "$DRY_RUN" -eq 1 ]; then
    while IFS= read -r f; do
      rel="${f#"$BLOBS_DIR/inbound/"}"
      log "dry-run: would copy $rel"
      copy_count=$((copy_count + 1))
    done < <(find "$BLOBS_DIR/inbound" -type f -mmin +"$age_min" 2>/dev/null || true)
  else
    # cp --parents is not portable; replicate the key tree by hand.
    while IFS= read -r f; do
      rel="${f#"$BLOBS_DIR/inbound/"}"
      target="$dest/$rel"
      mkdir -p "$(dirname "$target")"
      cp -p "$f" "$target"
      log "copied $rel"
      copy_count=$((copy_count + 1))
    done < <(find "$BLOBS_DIR/inbound" -type f -mmin +"$age_min" 2>/dev/null || true)
  fi
  log "copied $copy_count file(s) to $dest"
  exit 0
fi

# ---------------------------------------------------------------------------
# Path B/C: read the volume through a throwaway container (preferred), or,
# if that fails, through the host mountpoint with sudo.
# ---------------------------------------------------------------------------
command -v docker >/dev/null 2>&1 || die "docker not found on PATH and MFL_BLOBS_DIR not set"

pick_image() {
  # Prefer an image that already exists on the host; never pull without need.
  local candidate
  if [ -n "$IMAGE_HINT" ]; then
    candidate="$IMAGE_HINT"
    if docker image inspect "$candidate" >/dev/null 2>&1; then echo "$candidate"; return 0; fi
  fi
  for candidate in "$(_compose_image)" "mailflare:local" "alpine" "busybox"; do
    [ -n "$candidate" ] || continue
    if docker image inspect "$candidate" >/dev/null 2>&1; then echo "$candidate"; return 0; fi
  done
  echo ""
}

# Read the image reference out of the compose file, if it is pinned there.
_compose_image() {
  local compose="$BASE_DIR/docker-compose.yml"
  [ -f "$compose" ] || return 0
  awk '/^[[:space:]]*image:[[:space:]]*/ { sub(/^[[:space:]]*image:[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }' "$compose" 2>/dev/null || true
}

copy_via_docker() {
  # $1 = image; mounts the volume read-only and the rescue destination, copies with sh.
  docker run --rm \
    -v "$VOLUME:/data:ro" \
    -v "$RESCUE_ROOT:/rescue" \
    "$1" sh -c '
      cd /data/blobs/inbound || exit 3
      find . -type f -mmin +'"$age_min"' > /tmp/rescue-list || exit 4
      n=0
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        d="/rescue/'"$date_utc"'/$(dirname "$f")"
        mkdir -p "$d"
        cp "$f" "$d/"
        n=$((n+1))
      done < /tmp/rescue-list
      rm -f /tmp/rescue-list
      echo "$n"
    '
}

count_via_docker() {
  docker run --rm --user 0:0 -v "$VOLUME:/data:ro" "$1" sh -c "find /data/blobs/inbound -type f -mmin +$age_min | wc -l"
}

img="$(pick_image)"
if [ -z "$img" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then log "dry-run: no usable image on host, would pull busybox once"; img="busybox"; FORCE_PULL=1; else
    log "no usable image on host, pulling busybox once"
    docker pull busybox >/dev/null 2>&1 || true
    img="busybox"
  fi
fi
if [ "$FORCE_PULL" -eq 1 ] && [ "$DRY_RUN" -eq 0 ]; then
  log "pulling latest busybox for the container copy"
  docker pull busybox >/dev/null 2>&1 || true
fi
log "using image $img to read volume $VOLUME"

if [ "$DRY_RUN" -eq 1 ]; then
  n="$(count_via_docker "$img" 2>/dev/null || echo "?")"
  log "dry-run: would copy $n file(s) older than ${AGE_HOURS}h from volume $VOLUME to $dest"
  log "dry-run: copy command = docker run --rm -v $VOLUME:/data:ro -v $RESCUE_ROOT:/rescue $img sh -c ..."
  exit 0
fi

if copy_count="$(copy_via_docker "$img")" && [ -n "$copy_count" ]; then
  log "copied $copy_count file(s) to $dest"
  exit 0
fi

# ---------------------------------------------------------------------------
# Fallback: copy from the host mountpoint with sudo (root).
# ---------------------------------------------------------------------------
log "container copy failed, falling back to the host mountpoint"
mountpoint="$(docker volume inspect -f '{{ .Mountpoint }}' "$VOLUME")"
[ -n "$mountpoint" ] || die "cannot resolve mountpoint of volume $VOLUME"
log "volume $VOLUME mountpoint: $mountpoint"
src_dir="$mountpoint/blobs/inbound"
[ -d "$src_dir" ] || die "$src_dir does not exist on the host"
n="$(find "$src_dir" -type f -mmin +"$age_min" | wc -l)"
log "copying $n file(s) from host $src_dir (age > ${AGE_HOURS}h)"
while IFS= read -r f; do
  rel="${f#"$src_dir/"}"
  target="$dest/$rel"
  sudo mkdir -p "$(dirname "$target")"
  sudo cp -p "$f" "$target"
  log "copied $rel"
done < <(find "$src_dir" -type f -mmin +"$age_min")
log "copied $n file(s) to $dest (host fallback)"
