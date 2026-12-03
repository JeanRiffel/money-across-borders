#!/usr/bin/env bash
# Starts the whole local environment: shared infra, migrations, API, workers and web.
#
#   scripts/dev.sh [up|down|restart|status|logs [service]]
#
# Overridable: API_PORT, WEB_PORT, WEB_DIR, INFRA_DIR, STATE_DIR.
# `down` stops only the app processes; the infra containers are shared with
# other projects and are left running.
set -euo pipefail

API_DIR=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
WEB_DIR=${WEB_DIR:-$API_DIR/../money-across-borders-web}
INFRA_DIR=${INFRA_DIR:-$HOME/src/backend-engineering-lab/compose}
STATE_DIR=${STATE_DIR:-$HOME/.cache/money-across-borders-dev}
API_PORT=${API_PORT:-3002}
WEB_PORT=${WEB_PORT:-3001}

INFRA=(postgres redis rabbitmq kafka elasticsearch)
WORKERS=(outbox-relay outbox-relay-kafka account-created remittance-indexer)
SERVICES=(api "${WORKERS[@]}" web)

die() { echo "error: $*" >&2; exit 1; }

# A service is running while any process of its process group is alive. The cwd
# check guards against a stale pid file whose number was reused (e.g. after a reboot).
is_running() {
  local pid_file=$STATE_DIR/$1.pid pgid pid cwd
  [[ -f $pid_file ]] || return 1
  pgid=$(<"$pid_file")
  for pid in $(pgrep -g "$pgid" || true); do
    cwd=$(readlink "/proc/$pid/cwd" || true)
    [[ $cwd == "$(readlink -f "$API_DIR")"* || $cwd == "$(readlink -f "$WEB_DIR")"* ]] && return 0
  done
  return 1
}

port_busy() { [[ -n $(ss -ltnH "sport = :$1") ]]; }

# start <name> <dir> <command...>: detached, in its own process group.
start() {
  local name=$1 dir=$2
  shift 2
  if is_running "$name"; then
    echo "  $name already running"
    return
  fi
  (cd "$dir" && exec setsid "$@" >"$STATE_DIR/$name.log" 2>&1 </dev/null) &
  echo $! >"$STATE_DIR/$name.pid"
  echo "  $name started"
}

# wait_for <description> <command...>: retries for up to ~2 minutes.
wait_for() {
  local what=$1
  shift
  for _ in {1..60}; do
    "$@" >/dev/null 2>&1 && return 0
    sleep 2
  done
  die "timed out waiting for $what"
}

kafka_topics() {
  docker exec kafka /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 "$@"
}

start_infra() {
  local service stopped=()
  for service in "${INFRA[@]}"; do
    [[ $(docker inspect -f '{{.State.Running}}' "$service" 2>/dev/null) == true ]] || stopped+=("$service")
  done
  # Only touch what is down: `compose up` could recreate a running shared container.
  if ((${#stopped[@]})); then
    [[ -d $INFRA_DIR ]] || die "infra compose directory not found: $INFRA_DIR"
    (cd "$INFRA_DIR" && docker compose up -d "${stopped[@]}")
  fi

  wait_for postgres docker exec postgres pg_isready
  wait_for redis docker exec redis redis-cli ping
  wait_for rabbitmq docker exec rabbitmq rabbitmq-diagnostics check_port_connectivity
  wait_for elasticsearch curl -fsS localhost:9200/_cluster/health
  # The indexer worker exits on boot if its topic does not exist yet.
  wait_for kafka kafka_topics --create --if-not-exists --topic remittance.completed \
    --partitions 1 --replication-factor 1
}

up() {
  [[ -f $API_DIR/.env ]] || die "missing $API_DIR/.env (see .env.example)"
  [[ -d $API_DIR/node_modules ]] || die "run npm install in $API_DIR"
  [[ -d $WEB_DIR/node_modules ]] || die "run npm install in $WEB_DIR"
  mkdir -p "$STATE_DIR"

  is_running api || ! port_busy "$API_PORT" || die "port $API_PORT is in use (set API_PORT)"
  is_running web || ! port_busy "$WEB_PORT" || die "port $WEB_PORT is in use (set WEB_PORT)"

  echo "Infra..."
  start_infra

  echo "Migrations..."
  (cd "$API_DIR" && npm run db:migrate >"$STATE_DIR/migrate.log" 2>&1) ||
    die "migrations failed, see $STATE_DIR/migrate.log"

  echo "Services..."
  start api "$API_DIR" env PORT="$API_PORT" npm run dev
  wait_for "the API (see $STATE_DIR/api.log)" curl -fsS "localhost:$API_PORT/health/ready"

  local worker
  for worker in "${WORKERS[@]}"; do
    start "$worker" "$API_DIR" npm run "worker:$worker"
  done

  # Calls next directly so WEB_PORT can override the port fixed in `npm run dev`.
  start web "$WEB_DIR" env BACKEND_API_URL="http://localhost:$API_PORT" npx next dev -p "$WEB_PORT"
  wait_for "the web app (see $STATE_DIR/web.log)" curl -sS "localhost:$WEB_PORT"

  # Give workers that fail on boot time to exit before reporting.
  sleep 8
  status || die "some services did not stay up, see the logs in $STATE_DIR"

  echo
  echo "Web:      http://localhost:$WEB_PORT"
  echo "API docs: http://localhost:$API_PORT/docs"
  echo "Logs:     scripts/dev.sh logs [service]"
}

down() {
  local name pgid
  for name in "${SERVICES[@]}"; do
    if is_running "$name"; then
      pgid=$(<"$STATE_DIR/$name.pid")
      kill -TERM -- "-$pgid" 2>/dev/null || true
      for _ in {1..30}; do
        is_running "$name" || break
        sleep 0.5
      done
      if is_running "$name"; then kill -KILL -- "-$pgid" 2>/dev/null || true; fi
      echo "  $name stopped"
    fi
    rm -f "$STATE_DIR/$name.pid"
  done
}

status() {
  local name failed=0
  for name in "${SERVICES[@]}"; do
    if is_running "$name"; then
      echo "  up    $name"
    else
      echo "  DOWN  $name"
      failed=1
    fi
  done
  return $failed
}

case ${1:-up} in
  up) up ;;
  down) down ;;
  restart) down && up ;;
  status) status ;;
  logs)
    if [[ -n ${2:-} ]]; then
      tail -n 50 -f "$STATE_DIR/$2.log"
    else
      tail -n 10 -f "$STATE_DIR"/*.log
    fi
    ;;
  *) die "usage: scripts/dev.sh [up|down|restart|status|logs [service]]" ;;
esac
