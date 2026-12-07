#!/usr/bin/env bash
# Deploy this checkout to the internal SignuDoc install on llm1.
#
# Run by .github/workflows/deploy-signudoc.yml on every push to main — which
# is how a merged "Update SignuDoc" pull request reaches the server — and by
# hand for a recovery:
#
#   ./deploy/deploy.sh
#
# What it does, in order:
#   1. snapshots the database, ./data and .env (the same three things
#      backup.sh keeps) into /home/henri/backups/signudoc/pre-deploy-<stamp>;
#   2. builds signudoc:<commit> from the checkout (deploy/Dockerfile);
#   3. runs `docker compose up -d --wait`, which recreates the app container
#      and leaves the database container and its volume alone; migrations run
#      inside the new container before it serves a request;
#   4. polls the app; if it does not answer, puts the previous image back and
#      exits non-zero, so the Actions run goes red.
#
# Rolling the *schema* back is not something this script can do: migrations
# are forward-only. The pre-deploy snapshot is the way back, by hand.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The install. These paths are the ones in /home/henri/repos/signudoc and are
# deliberately outside the Actions work directory, which is wiped per run.
SIGNUDOC_ENV_FILE="${SIGNUDOC_ENV_FILE:-/home/henri/repos/signudoc/.env}"
SIGNUDOC_DATA_DIR="${SIGNUDOC_DATA_DIR:-/home/henri/repos/signudoc/data}"
SIGNUDOC_BACKUP_DIR="${SIGNUDOC_BACKUP_DIR:-/home/henri/backups/signudoc}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:3210/}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-240}"
APP_CONTAINER="${APP_CONTAINER:-signudoc-app-1}"
PUBLISHED_PORT="${PUBLISHED_PORT:-3210}"

export SIGNUDOC_ENV_FILE SIGNUDOC_DATA_DIR

COMPOSE=(docker compose --project-directory "$REPO_ROOT"
         -f "$REPO_ROOT/deploy/docker-compose.yml"
         --env-file "$SIGNUDOC_ENV_FILE")

log() { printf '%s %s\n' "$(date -Is)" "$*"; }

# The app answers on / with a redirect (307) to setup, sign-in or the app, so
# any answer below 500 means the process is serving. 502/503 mean Apache or
# the container is not ready yet; keep waiting.
probe() {
  local code
  code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$HEALTH_URL" || true)"
  [[ "$code" =~ ^[1-5][0-9][0-9]$ ]] && [ "$code" -lt 500 ]
}

wait_for_app() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if probe; then
      log "app answered on $HEALTH_URL"
      return 0
    fi
    sleep 5
  done
  log "app did not answer on $HEALTH_URL within ${HEALTH_TIMEOUT}s"
  return 1
}

snapshot() {
  local stamp dest final
  stamp="$(date +%Y%m%d-%H%M%S)"
  final="$SIGNUDOC_BACKUP_DIR/pre-deploy-$stamp"
  # Written under .partial and renamed at the end, so a directory without the
  # suffix is a complete snapshot and a leftover .partial is one to ignore.
  dest="$final.partial"
  log "snapshot before deploy: $final"
  rm -rf "$dest"
  mkdir -p "$dest"
  chmod 700 "$SIGNUDOC_BACKUP_DIR" "$dest"

  "${COMPOSE[@]}" exec -T db pg_dump -U signudoc -d signudoc \
      --no-owner --no-privileges -Fc > "$dest/db.dump"
  "${COMPOSE[@]}" exec -T db pg_restore --list < "$dest/db.dump" > /dev/null
  log "db.dump ok ($(du -h "$dest/db.dump" | cut -f1))"

  tar -czf "$dest/data.tar.gz" -C "$(dirname "$SIGNUDOC_DATA_DIR")" \
      "$(basename "$SIGNUDOC_DATA_DIR")"
  cp "$SIGNUDOC_ENV_FILE" "$dest/env.bak"
  chmod 600 "$dest/env.bak"
  mv "$dest" "$final"
  log "data.tar.gz and env.bak ok ($(du -sh "$final" | cut -f1))"
}

# --- preflight ------------------------------------------------------------
[ -f "$SIGNUDOC_ENV_FILE" ] || { log "no env file at $SIGNUDOC_ENV_FILE"; exit 1; }
[ -d "$SIGNUDOC_DATA_DIR" ] || { log "no data directory at $SIGNUDOC_DATA_DIR"; exit 1; }
grep -q '^POSTGRES_PASSWORD=' "$SIGNUDOC_ENV_FILE" || { log "POSTGRES_PASSWORD missing from $SIGNUDOC_ENV_FILE"; exit 1; }
docker info > /dev/null 2>&1 || { log "docker is not reachable"; exit 1; }

TAG="$(git -C "$REPO_ROOT" rev-parse --short=8 HEAD)"
IMAGE="signudoc:$TAG"
PREV_IMAGE="$(docker inspect --format '{{.Config.Image}}' "$APP_CONTAINER" 2>/dev/null || true)"

# The compose file reads SIGNUDOC_IMAGE, and compose interpolates the whole
# file even for `exec` against the running database, so it has to be set
# before the snapshot, not only before `up`.
export SIGNUDOC_IMAGE="$IMAGE"

log "deploying $IMAGE (previously: ${PREV_IMAGE:-none})"

# Catch a compose file that cannot render before anything is touched.
"${COMPOSE[@]}" config -q || { log "compose file does not render with this env file"; exit 1; }

snapshot

# --- build ----------------------------------------------------------------
log "building $IMAGE"
docker build -f "$REPO_ROOT/deploy/Dockerfile" -t "$IMAGE" "$REPO_ROOT"

# --- swap -----------------------------------------------------------------

rollback() {
  if [ -z "$PREV_IMAGE" ]; then
    log "no previous image to roll back to"
    return 1
  fi
  log "rolling the container back to $PREV_IMAGE"
  log "NOTE: migrations already applied by $IMAGE are not undone; the"
  log "      schema is forward-only. Restore $SIGNUDOC_BACKUP_DIR/pre-deploy-*"
  log "      if the database has to go back too."
  SIGNUDOC_IMAGE="$PREV_IMAGE" "${COMPOSE[@]}" up -d --wait --wait-timeout 300 \
    && wait_for_app \
    && log "previous image is serving again"
}

if ! "${COMPOSE[@]}" up -d --wait --wait-timeout 300; then
  log "docker compose up failed"
  "${COMPOSE[@]}" logs --tail 80 app || true
  rollback || true
  exit 1
fi

if ! wait_for_app; then
  "${COMPOSE[@]}" logs --tail 120 app || true
  rollback || true
  exit 1
fi

# --- clean up -------------------------------------------------------------
# Keep the image just deployed and the one it replaced (the rollback target),
# drop older signudoc:<commit> tags so /srv does not fill up.
for old in $(docker images --format '{{.Repository}}:{{.Tag}}' \
              | grep -E '^signudoc:[0-9a-f]{8}$' \
              | grep -v -x -e "$IMAGE" -e "${PREV_IMAGE:-//}"); do
  log "removing $old"
  docker rmi "$old" > /dev/null 2>&1 || true
done

log "deployed $IMAGE"
"${COMPOSE[@]}" ps
