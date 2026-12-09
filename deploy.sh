#!/usr/bin/env bash
# =============================================================================
# EchoRoute webhook-proxy deploy, split into stages so Jenkins can show each one.
#
#   deploy.sh checkout   git pull (fast-forward only, fails on a dirty tree)
#   deploy.sh install    npm ci for frontend + backend
#   deploy.sh build      vite build of the dashboard
#   deploy.sh release    pm2 reload (or first start) + pm2 save
#   deploy.sh verify     proves it is live: pm2 online + stable, HTTP 200 locally and via nginx
#   deploy.sh all        every stage above, in order (manual use)
#   deploy.sh reset-admin   reset the dashboard admin user (replaces the old --reset-db flag)
#
# Jenkins runs each stage as: sudo /root/apps/webhook-proxy/deploy.sh <stage>
# =============================================================================
set -Eeuo pipefail

APP="echoroute-webhook-proxy"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT=3550
LOCAL_URL="http://127.0.0.1:${PORT}/webhook/dashboard/"
PUBLIC_HOST="buildwithkulshresth.com"

log()  { echo "▶ $*"; }
die()  { echo "✖ $*" >&2; exit 1; }
trap 'echo "✖ stage failed at line $LINENO: $BASH_COMMAND" >&2' ERR

npm_install() { if [ -f package-lock.json ]; then npm ci "$@"; else npm install "$@"; fi; }

stage_checkout() {
  cd "$DIR"
  [ -z "$(git status --porcelain --untracked-files=no)" ] || {
    git status --short; die "server working tree has local changes; refusing to pull"; }
  local before after
  before=$(git rev-parse --short HEAD)
  git fetch --prune origin
  git pull --ff-only
  after=$(git rev-parse --short HEAD)
  log "commit: $before -> $after  ($(git log -1 --format=%s))"
}

stage_install() {
  log "frontend deps";  (cd "$DIR/frontend" && npm_install)
  log "backend deps";   (cd "$DIR/backend"  && npm_install --omit=dev)
}

stage_build() {
  log "building dashboard"
  (cd "$DIR/frontend" && npm run build)
  [ -d "$DIR/frontend/dist" ] || [ -d "$DIR/frontend/build" ] || die "no frontend build output found"
}

stage_release() {
  command -v pm2 >/dev/null || die "pm2 not found in PATH"
  cd "$DIR/backend"
  if pm2 describe "$APP" >/dev/null 2>&1; then
    log "reloading $APP"
    pm2 reload "$APP" --update-env
  else
    log "first start of $APP"
    pm2 start src/server.js --name "$APP" --time
  fi
  pm2 save >/dev/null
  pm2 list
}

pm2_field() { # field name from pm2 jlist, e.g. status / restart_time
  pm2 jlist | node -e '
    const l = JSON.parse(require("fs").readFileSync(0, "utf8")).find(p => p.name === process.argv[1]);
    if (!l) { process.exit(2); }
    console.log(l.pm2_env[process.argv[2]]);' "$APP" "$1"
}

stage_verify() {
  log "waiting for $LOCAL_URL (up to 30s)"
  local code="000"
  for _ in $(seq 1 30); do
    code=$(curl -s -o /dev/null -w '%{http_code}' "$LOCAL_URL" || true)
    [ "$code" = "200" ] && break
    sleep 1
  done
  [ "$code" = "200" ] || die "local check failed: HTTP $code from $LOCAL_URL (see: pm2 logs $APP --lines 50)"
  log "local   HTTP 200"

  local status r1 r2
  status=$(pm2_field status);  [ "$status" = "online" ] || die "pm2 status is '$status', expected online"
  r1=$(pm2_field restart_time); sleep 5; r2=$(pm2_field restart_time)
  [ "$r1" = "$r2" ] || die "process is crash-looping (restarts $r1 -> $r2 in 5s)"
  log "pm2     online, stable (restarts: $r2)"

  code=$(curl -s -o /dev/null -w '%{http_code}' -H "Host: $PUBLIC_HOST" "http://127.0.0.1/webhook/dashboard/" || true)
  [ "$code" = "200" ] || die "nginx route failed: HTTP $code for /webhook/dashboard/"
  log "nginx   HTTP 200 for https://$PUBLIC_HOST/webhook/dashboard/"
  echo "✔ $APP is live"
}

stage_reset_admin() { cd "$DIR/backend" && node src/resetAdmin.js; }

case "${1:-all}" in
  checkout) stage_checkout ;;
  install)  stage_install ;;
  build)    stage_build ;;
  release)  stage_release ;;
  verify)   stage_verify ;;
  reset-admin) stage_reset_admin ;;
  all)      stage_checkout; stage_install; stage_build; stage_release; stage_verify ;;
  *) die "usage: deploy.sh {checkout|install|build|release|verify|all|reset-admin}" ;;
esac
