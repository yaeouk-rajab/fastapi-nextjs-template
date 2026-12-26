#!/usr/bin/env bash
# Runs the built backend and frontend production images together against a real
# Postgres and Redis, registers and logs in a user through the frontend, then
# checks both shut down cleanly.
#
# usage: smoke-test.sh <backend-image> <frontend-image>
#
# Starts its own Postgres and Redis, so it needs only Docker, with ports 3000,
# 5432, 6379 and 8000 free. The containers are removed on exit, after their logs
# are printed.
set -euo pipefail

backend="${1:?backend image}"
frontend="${2:?frontend image}"
username=smoke-user
password=smoke-test-password-not-for-production
jwt_key="$(head -c 48 /dev/urandom | base64)" # throwaway, new on every run

cleanup() {
  for c in starterapp-smoke-backend starterapp-smoke-frontend; do
    echo "--- $c logs"
    docker logs "$c" 2>&1 || true
  done
  docker rm -fv starterapp-smoke-backend starterapp-smoke-frontend \
    starterapp-smoke-db starterapp-smoke-redis >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
  echo "::error::$1"
  exit 1
}

# wait_for <url> <container>
wait_for() {
  for _ in $(seq 1 45); do
    if curl -fsS "$1" >/dev/null 2>&1; then return 0; fi
    [ "$(docker inspect -f '{{.State.Running}}' "$2")" = true ] || break
    sleep 2
  done
  fail "$2 never answered $1"
}

docker run -d --name starterapp-smoke-db --network host \
  -e POSTGRES_USER=starterapp -e POSTGRES_PASSWORD=starterapp -e POSTGRES_DB=starterapp \
  mirror.gcr.io/library/postgres:16 >/dev/null
docker run -d --name starterapp-smoke-redis --network host \
  mirror.gcr.io/library/redis:7-alpine >/dev/null
ready=
for _ in $(seq 1 30); do
  # -h forces TCP: the image's temporary init server listens on a socket only.
  if docker exec starterapp-smoke-db pg_isready -q -h 127.0.0.1 -U starterapp &&
    docker exec starterapp-smoke-redis redis-cli ping >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
[ -n "$ready" ] || fail "PostgreSQL or Redis never became ready"

# The backend image applies the migrations itself before serving.
docker run -d --name starterapp-smoke-backend --network host \
  -e DATABASE_ADMIN_URL=postgresql+psycopg://starterapp:starterapp@localhost:5432/starterapp \
  -e DATABASE_URL=postgresql+psycopg://starterapp_app:starterapp_app_dev_only@localhost:5432/starterapp \
  -e APP_DB_ROLE=starterapp_app \
  -e APP_DB_PASSWORD=starterapp_app_dev_only \
  -e REDIS_URL=redis://localhost:6379/0 \
  -e "JWT_SECRET_KEY=$jwt_key" \
  -e WEB_CONCURRENCY=2 \
  "$backend" >/dev/null
wait_for http://localhost:8000/ready starterapp-smoke-backend

docker run -d --name starterapp-smoke-frontend --network host \
  -e BACKEND_URL=http://localhost:8000 \
  "$frontend" >/dev/null
wait_for http://localhost:3000/api/health starterapp-smoke-frontend

# post <path> <password>: prints the response headers.
post() {
  curl -sS -o /dev/null -D - "http://localhost:3000$1" \
    -H 'Content-Type: application/json' \
    --data "{\"username\":\"$username\",\"password\":\"$2\"}"
}

# status <headers>
status() {
  head -n1 <<<"$1" | cut -d' ' -f2
}

headers="$(post /api/auth/register "$password")"
[ "$(status "$headers")" = 201 ] || fail "registration failed: $headers"

headers="$(post /api/auth/login wrong-password-entirely)"
[ "$(status "$headers")" = 401 ] || fail "a wrong password was not refused: $headers"
if grep -qi '^set-cookie: starterapp_session=' <<<"$headers"; then
  fail "a wrong password was given a session"
fi

headers="$(post /api/auth/login "$password")"
[ "$(status "$headers")" = 200 ] || fail "login failed: $headers"
cookie="$(grep -i '^set-cookie: starterapp_session=' <<<"$headers" | sed 's/^[^:]*: //; s/;.*//' | tr -d '\r')"
[ -n "$cookie" ] || fail "login set no session cookie"

me="$(curl -fsS -H "Cookie: $cookie" http://localhost:3000/api/auth/me)"
grep -qF "\"$username\"" <<<"$me" || fail "the session did not identify the user: $me"
code="$(curl -sS -o /dev/null -w '%{http_code}' http://localhost:3000/api/auth/me)"
[ "$code" = 401 ] || fail "a request without a session got $code"
curl -fsS -o /dev/null http://localhost:3000/ || fail "the home page did not load"
echo "registered and logged in through the frontend"

# expect_exit <container> <code>: stops it with SIGTERM and checks the exit code.
# A container that ignores the signal is killed and exits with 137 instead.
expect_exit() {
  docker stop --time 40 "$1" >/dev/null
  exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$1")
  [ "$exit_code" = "$2" ] || fail "$1 exited with code $exit_code on SIGTERM"
}
# Next.js exits with 143 (128 + SIGTERM) on purpose after closing its server.
expect_exit starterapp-smoke-frontend 143
expect_exit starterapp-smoke-backend 0
