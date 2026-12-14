#!/usr/bin/env bash
# The NeptoneD docker compose stack for the iOS end-to-end suite, isolated from every other
# stack: compose project neptone-iose2e[-ID], image tag iose2e, loopback ports 58443-58445.
#
#   E2E/stack.sh sync     copy the NeptoneD checkout (read only) to E2E/.build/neptoned
#   E2E/stack.sh images   build the stack images (api, indexer, podcast tools, toolbox)
#   E2E/stack.sh up       start: PKI, init, scan, API, test devices, strict-mTLS smoke
#   E2E/stack.sh enroll-code ACCOUNT DEVICE    print a neptone://enroll?... text
#   E2E/stack.sh down | clean | logs DIR | compose ARGS...
#
# NEPTONED_DIR picks the checkout (default ~/repos/NeptoneD/.worktrees/integration).
# FIXTURE_SET=real (default) uses the open-licensed corpus in FIXTURE_CACHE; synthetic
# generates the tiny ffmpeg set inside the build copy. The make targets write into their
# tree, so they run on the copy; bind mounts need it under ~/repos (not /private/tmp).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
build="$here/.build"
copy="$build/neptoned"
neptoned="${NEPTONED_DIR:-$HOME/repos/NeptoneD/.worktrees/integration}"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/go/bin"
export GOTOOLCHAIN=go1.27.5 GOWORK=off
[[ -z ${E2E_STACK_ID:-} || $E2E_STACK_ID =~ ^[a-f0-9]{16}$ ]] || exit 2
[[ -z ${E2E_IMAGE_SUFFIX:-} || $E2E_IMAGE_SUFFIX =~ ^[a-z0-9]+$ ]] || exit 2
export NEPTONE_IMAGE_TAG="iose2e${E2E_IMAGE_SUFFIX:-}" NEPTONE_COMPOSE_PROJECT="neptone-iose2e${E2E_STACK_ID:+-$E2E_STACK_ID}"
export NEPTONE_ADVERTISED_API_PORT=${NEPTONE_ADVERTISED_API_PORT:-58447} # control.py relay
export NEPTONE_API_PORT=${NEPTONE_API_PORT:-58443} NEPTONE_ENROLL_PORT=${NEPTONE_ENROLL_PORT:-58444} NEPTONE_CONSOLE_PORT=${NEPTONE_CONSOLE_PORT:-58445}
# Inside the copy: the refusal-suite build writes to /src/<path relative to the tree>.
export NEPTONE_DEV_OUT="$copy/deploy/compose/.dev"
export FIXTURE_SET=${FIXTURE_SET:-real}
fixture_cache="${FIXTURE_CACHE:-$HOME/repos/NeptoneD/.worktrees/fixtures-ci/fixtures/cache}"
if [[ $FIXTURE_SET == real ]]; then
  export NEPTONE_MEDIA_ROOT="$fixture_cache/real/libraries" NEPTONE_PODCAST_BUNDLES="$fixture_cache/real/podcasts/bundles"
else
  export NEPTONE_MEDIA_ROOT="$copy/fixtures/cache/synthetic/libraries" NEPTONE_PODCAST_BUNDLES="$copy/fixtures/cache/synthetic/podcasts/bundles"
fi
compose_files=(-f "$copy/deploy/compose/compose.yaml")
case ${E2E_STORAGE:-sqlite} in
  sqlite) ;;
  postgresql)
    export NEPTONE_COMPOSE_EXTRA=e2e-postgresql.compose.yaml
    compose_files+=(-f "$copy/deploy/compose/$NEPTONE_COMPOSE_EXTRA")
    export NEPTONE_CONFIG_OVERLAY="$build/pg-config.json"
    ;;
  *) echo "E2E_STORAGE must be sqlite or postgresql" >&2; exit 2 ;;
esac
compose() { docker compose --project-name "$NEPTONE_COMPOSE_PROJECT" "${compose_files[@]}" "$@"; }

# The disposable server and private database network are shared with the
# NeptoneD system-test design. Only the reviewer identity leaves pgfixture.
start_database() {
  compose up -d --wait --wait-timeout 90 pgfixture
  compose exec -T pgfixture tar -C /tmp/fixture -cf - ca.crt reviewer.crt reviewer.key |
    compose run --rm -T --no-deps --user 0 --entrypoint bash pgfixture -ec '
      tar --no-same-owner -C /client -xf -
      chmod 0400 /client/*
      chown 65532:65532 /client/*
    '
  python3 -I - "$NEPTONE_CONFIG_OVERLAY" <<'PY'
import json, sys
storage = dict(engine="postgresql", host="pgfixture", port=5432,
               database="neptone", user="reviewer", root_ca="/db-certs/ca.crt",
               certificate="/db-certs/reviewer.crt", key="/db-certs/reviewer.key")
with open(sys.argv[1], "w") as f:
    json.dump({section: {"storage": storage} for section in ("init", "api")}, f)
PY
}

check_database() {
  # Require live application sessions, including the long-lived writer.
  # A healthy but unused PostgreSQL fixture cannot satisfy this check.
  local verified
  verified=$(compose exec -T pgfixture psql -XAt -v ON_ERROR_STOP=1 -h /tmp/fixture -U postgres postgres -c "
    SELECT count(*) > 0 AND bool_and(s.ssl AND s.version = 'TLSv1.3' AND s.client_dn IS NOT NULL)
    FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid)
    WHERE a.datname = 'neptone' AND a.usename = 'reviewer'")
  [[ $verified == t ]] || { echo "Missing authenticated TLS 1.3 database sessions" >&2; exit 1; }
  echo "PostgreSQL application sessions verified over mutual TLS 1.3"
}

sync_copy() {
  mkdir -p "$build"
  rsync -a --delete --exclude .git --exclude fixtures/cache --exclude deploy/compose/.dev --exclude console/node_modules --exclude e2e/.work --exclude e2e/artifacts "$neptoned/" "$copy/"
  local revision
  revision=$(git -C "$neptoned" rev-parse HEAD)
  if [[ -n $(git -C "$neptoned" status --porcelain --untracked-files=normal) ]]; then
    revision="$revision-dirty"
  fi
  printf '%s\n' "$revision" >"$build/neptoned.rev"
  # The admin console image is not needed here (the suite uses the operator API), and it
  # fails to build when the console's generated API types lag the spec. Skip it.
  python3 -I - "$copy/scripts/dev-stack.sh" "$copy/scripts/build-images.sh" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
s = s.replace("console_up() {\n", "console_up() {\n  [[ ${NEPTONE_E2E_NO_CONSOLE:-} == 1 ]] && { log \"admin console skipped (iOS e2e)\"; return 0; }\n", 1)
# Enrollment codes advertise the API through E2E/control.py's relay (TLS evidence, offline).
# The render_config line passes the server name, enroll port, then API port to its script.
old = '"$NEPTONE_SERVER_NAME" "$NEPTONE_ENROLL_PORT" "$NEPTONE_API_PORT"'
if old not in s:
    sys.exit("stack.sh: dev-stack.sh render_config changed; cannot advertise the relay port")
s = s.replace(old, '"$NEPTONE_SERVER_NAME" "$NEPTONE_ENROLL_PORT" "${NEPTONE_ADVERTISED_API_PORT:-$NEPTONE_API_PORT}"', 1)
p.write_text(s)
p = pathlib.Path(sys.argv[2]); s = p.read_text()
s = s.replace("  stack|all)\n", "  stack|all)\n    [[ ${NEPTONE_E2E_NO_CONSOLE:-} == 1 ]] && what=stack-no-console\n", 1)
s = s.replace("    console\n    ;;", "    [[ $what == stack-no-console ]] || console\n    ;;", 1)
p.write_text(s)
PY
}

case "${1:-}" in
  sync) sync_copy ;;
  images)
    [[ -d $copy ]] || sync_copy
    (cd "$copy" && NEPTONE_SOURCE_REVISION="$(cat "$build/neptoned.rev")" NEPTONE_E2E_NO_CONSOLE=1 GO_IMAGE=$(sed -n 's/^GO_IMAGE ?= //p' Makefile) scripts/build-images.sh stack)
    if [[ ${E2E_STORAGE:-sqlite} == postgresql ]]; then
      (cd "$copy" && docker build --build-arg FFMPEG_IMAGE="neptone-ffmpeg:$NEPTONE_IMAGE_TAG" \
        --build-arg NEPTONE_REVISION="$(cat "$build/neptoned.rev")" --target api \
        -f deploy/images/Dockerfile.postgres18 -t "neptone-api-postgres:$NEPTONE_IMAGE_TAG" .)
    fi
    (cd "$copy" && make go-cache-volume)
    ;;
  up)
    [[ -d $copy ]] || sync_copy
    if [[ $FIXTURE_SET == synthetic && ! -f $copy/fixtures/cache/synthetic/libraries/music-main/.neptone-library ]]; then
      (cd "$copy" && make fixtures-synthetic)
    fi
    if [[ ${E2E_STORAGE:-sqlite} == postgresql ]]; then start_database; fi
    NEPTONE_SOURCE_REVISION="$(cat "$build/neptoned.rev")" NEPTONE_E2E_NO_CONSOLE=1 "$copy/scripts/dev-stack.sh" up
    if [[ ${E2E_STORAGE:-sqlite} == postgresql ]]; then check_database; fi
    ;;
  enroll-code) "$copy/scripts/dev-stack.sh" enroll-code "$2" "$3" ;;
  down) "$copy/scripts/dev-stack.sh" down ;;
  clean) "$copy/scripts/dev-stack.sh" clean ;;
  logs) "$copy/scripts/dev-stack.sh" collect "$2" ;;
  compose) shift; compose "$@" ;;
  *) sed -n '2,14p' "$0"; exit 2 ;;
esac
