#!/usr/bin/env bash
# Smoke for ftw-0x-beta under Supervisor-like conditions, against the real
# FTW 0.x package (scripts/smoke.sh targets the 3.x fixture, whose empty
# config real 0.x Core rejects).
#   Supervisor-addressed ingress, /data volume with options.json, Docker init, uid 100:101,
#   setup wizard healthy, valid config -> /api/health, restart persistence,
#   custom drivers in the addon_config folder at /config, moved there from
#   /data/drivers and loaded by Core (one replacing a shipped driver), cold
#   backup (stop, tar /data and /config, restore into fresh volumes, Core
#   loads the restored drivers), Core death
#   ends the container. Supervisor here offers no MQTT broker, so the
#   broker lookup must fail and Core must start anyway.
set -Eeuo pipefail
image=${1:?usage: smoke_native.sh IMAGE}
port=18099
network="ftw0x-ingress-${RANDOM}"
proxy="ftw0x-supervisor-${RANDOM}"
name="ftw0x-smoke-${RANDOM}"; vol="ftw0x-data-${RANDOM}"; vol2="${vol}-restored"
cfg="ftw0x-config-${RANDOM}"; cfg2="${cfg}-restored"
tmp="$(mktemp -d)"
log() { printf 'smoke-native: %s\n' "$*"; }
fail() { printf 'smoke-native: FAIL %s\n' "$*" >&2; exit 1; }
cleanup() {
  local s=$?
  if [[ $s -ne 0 ]]; then docker logs "${name}" 2>&1 | tail -20 >&2 || true; fi
  docker rm -f "${name}" >/dev/null 2>&1 || true
  docker rm -f "${proxy}" >/dev/null 2>&1 || true
  docker network rm "${network}" >/dev/null 2>&1 || true
  docker volume rm "${vol}" "${vol2}" "${cfg}" "${cfg2}" >/dev/null 2>&1 || true
  rm -rf "${tmp}"
}
trap cleanup EXIT

# Ownership repair must stop before touching a linked file or nested mount.
docker run --rm --network none --entrypoint bash "${image}" -ceu '
  mkdir -p /data /outside
  touch /outside/marker
  ln -s /outside /data/drivers
  if /usr/local/bin/run.sh 2>/tmp/error; then exit 1; fi
  grep -q "/data/drivers must not be a link" /tmp/error
  test "$(stat -c %u:%g /outside/marker)" = 0:0
'
docker run --rm --network none --entrypoint bash "${image}" -ceu '
  mkdir -p /data
  touch /data/state.db
  ln /data/state.db /data/linked
  if /usr/local/bin/run.sh 2>/tmp/error; then exit 1; fi
  grep -q "/data contains a hard link" /tmp/error
  test "$(stat -c %u:%g /data/linked)" = 0:0
'
docker run --rm --network none --mount type=tmpfs,destination=/data/nested \
  --entrypoint bash "${image}" -ceu '
  touch /data/state.db
  if /usr/local/bin/run.sh 2>/tmp/error; then exit 1; fi
  grep -q "/data contains a nested mount" /tmp/error
  test "$(stat -c %u:%g /data/state.db)" = 0:0
'
log "restore repair refuses links and nested mounts"

# A fixture Core that exits at once, so the steps below test run.sh's
# preparation without starting FTW. run.sh execs Core, so exit 23 reaches
# the test unchanged.
cat > "${tmp}/core-exit" <<'CORE'
#!/bin/sh
exit 23
CORE
chmod 0555 "${tmp}/core-exit"

# With Supervisor's addon_config mount at /config, custom drivers move from
# /data/drivers into /config/drivers once, without overwriting or following.
docker run --rm --network none --mount type=tmpfs,destination=/config   --mount "type=bind,source=${tmp}/core-exit,target=/app/ftw,readonly"   --entrypoint bash "${image}" -ceu '
  mkdir -p /data/drivers/.ftw-draft /config/drivers
  echo "-- moved" >/data/drivers/moved.lua
  echo "-- draft" >/data/drivers/.ftw-draft/record.json
  echo "-- same" >/data/drivers/same.lua; echo "-- same" >/config/drivers/same.lua
  echo "-- old" >/data/drivers/clash.lua; echo "-- new" >/config/drivers/clash.lua
  echo "-- added by samba" >/config/drivers/samba.lua
  ln -s /etc/hostname /data/drivers/linked.lua
  echo "{}" >/data/boot-incident.json
  status=0; /usr/local/bin/run.sh 2>/tmp/error || status=$?
  test "$status" = 23
  test ! -e /data/boot-incident.json
  grep -Fxq -- "-- moved" /config/drivers/moved.lua; test ! -e /data/drivers/moved.lua
  grep -Fxq -- "-- draft" /config/drivers/.ftw-draft/record.json
  test ! -e /data/drivers/same.lua
  grep -Fxq -- "-- new" /config/drivers/clash.lua; grep -Fxq -- "-- old" /data/drivers/clash.lua
  test -L /data/drivers/linked.lua; test ! -e /config/drivers/linked.lua
  grep -q "left /data/drivers/clash.lua in place" /tmp/error
  grep -q "left /data/drivers/linked.lua in place; it holds a link" /tmp/error
  test -z "$(find /config/drivers -name ".ftw-moving-*")"
  test "$(stat -c %u:%g /config/drivers/moved.lua)" = 100:101
  test "$(stat -c %u:%g /config/drivers/samba.lua)" = 100:101
  test "$(stat -c %u:%g /etc/hostname)" = 0:0
'
docker run --rm --network none --mount type=tmpfs,destination=/config   --entrypoint bash "${image}" -ceu '
  mkdir -p /outside; ln -s /outside /config/drivers
  if /usr/local/bin/run.sh 2>/tmp/error; then exit 1; fi
  grep -q "/config/drivers must not be a link" /tmp/error
'
log "custom drivers move to /config/drivers once, without overwriting or following links; old boot record removed"

run() {
  local -a docker_args
  read -r -a docker_args <<< "${FTW_SMOKE_DOCKER_ARGS:-}"
  docker run -d --init "${docker_args[@]}" --network "${network}" --ip 172.30.33.10 \
    --add-host supervisor:172.30.32.2 -e SUPERVISOR_TOKEN=smoke-token \
    --name "${name}" -v "$1:/data" -v "$2:/config" "${image}" >/dev/null
}
healthy() {
  for _ in $(seq 1 90); do
    [[ "$(docker inspect -f '{{.State.Health.Status}}' "${name}" 2>/dev/null)" == healthy ]] && return 0
    [[ "$(docker inspect -f '{{.State.Running}}' "${name}")" == true ]] || fail "container exited"
    sleep 1
  done
  fail "not healthy in 90s"
}
request() {
  local path=$1; shift
  docker exec "${proxy}" curl -fsS -m 5 \
    -H 'X-Ingress-Path: /api/hassio_ingress/smoke' -H 'X-Remote-User-Id: smoke-owner' \
    "$@" "http://172.30.33.10:${port}${path}"
}
http() { request "$1" -o /dev/null -w '%{http_code}'; }

docker network create --subnet 172.30.32.0/23 "${network}" >/dev/null
docker run -d --no-healthcheck --network "${network}" --ip 172.30.32.2 \
  --name "${proxy}" --entrypoint sleep "${image}" infinity >/dev/null

docker volume create "${vol}" >/dev/null
docker volume create "${cfg}" >/dev/null
# Supervisor writes options.json into /data as root before start.
docker run --rm -v "${vol}:/data" --entrypoint sh "${image}" -c 'echo "{}" >/data/options.json'
run "${vol}" "${cfg}"; healthy
log "fresh install healthy (setup wizard); /setup -> $(http /setup)"
docker exec "${name}" bash -ceu 'test "$FTW_SELFUPDATE_ENABLED" = 0; test "$FTW_BUNDLE" = home_assistant_addon; test "$FTW_HA_INGRESS" = 1'
# Capture before grep: with pipefail, `cmd | grep -q` fails when grep stops
# reading early and cmd dies of SIGPIPE.
logs="$(docker logs "${name}" 2>&1)"
grep -q 'Home Assistant has no MQTT broker' <<<"${logs}" || fail "MQTT broker lookup did not report"
owner="$(docker exec "${name}" sh -c 'for p in /proc/[0-9]*; do [ "$p" = "/proc/$$" ] && continue; tr "\\0" " " <$p/cmdline 2>/dev/null | grep -q -- "/app/ftw -config" && stat -c %u:%g $p; done; true' | awk 'NR==1')"
[[ "${owner}" == 100:101 ]] || fail "Core runs as ${owner}, want 100:101"
log "Core runs as ${owner}"
core_env="$(docker exec "${name}" sh -c 'for p in /proc/[0-9]*; do [ "$p" = "/proc/$$" ] && continue; tr "\\0" " " <$p/cmdline 2>/dev/null | grep -q -- "/app/ftw -config" && tr "\\0" "\\n" <$p/environ; done; true')"
[[ "${core_env}" != *FTW_HA_MQTT_HOST=* ]] || fail "Core got an MQTT broker that Supervisor never offered"
log "no broker offered: Core started without one"
[[ "$(http /)" == 302 ]] || fail "setup redirect"
headers="$(request / -D - -o /dev/null | tr -d '\r')"
grep -Fqi 'location: /api/hassio_ingress/smoke/setup' <<<"${headers}" || fail "redirect escaped HA"
log "web UI through Supervisor -> 200"
# Copying ingress headers from a different peer must not open the UI.
blocked=$(docker exec "${name}" curl -s -m 5 -o /dev/null -w '%{http_code}' \
  -H 'X-Ingress-Path: /api/hassio_ingress/smoke' -H 'X-Remote-User-Id: forged' \
  "http://127.0.0.1:${port}/setup")
[[ "$blocked" == 403 ]] || fail "loopback headers bypassed ingress"
setup="$(request /setup)"
grep -q '/api/hassio_ingress/smoke/setup.js' <<<"${setup}" || fail "setup asset URL escaped HA"

docker exec -u 100:101 "${name}" sh -c 'cat >/data/config.yaml <<Y
site:
  name: "HA smoke"
fuse:
  max_amps: 16
  phases: 3
  voltage: 230
drivers: []
api:
  port: 8080
Y
'
# Drivers added through Samba or the File editor belong to root: a new one,
# and one with a shipped driver's file name, which must replace that driver.
docker exec "${name}" sh -ec '
  { echo "-- user marker"; sed -e "s/id = \"sdm630\"/id = \"ha_smoke_meter\"/" \
    -e "s/name = \"Eastron SDM630 meter\"/name = \"HA smoke meter\"/" /app/drivers/sdm630.lua; } \
    >/config/drivers/custom.lua
  sed "s/version = \"[^\"]*\"/version = \"99.0.0\"/" /app/drivers/sdm630.lua >/config/drivers/sdm630.lua
'
docker restart -t 30 "${name}" >/dev/null; healthy
[[ "$(http /api/health)" == 200 ]] || fail "/api/health after config"
docker exec "${name}" sh -ec 'test "$(stat -c %u:%g /config/drivers/custom.lua)" = 100:101'
# Core must list both from /config/drivers, the first before its own driver.
custom_drivers_loaded() {
  request /api/drivers/catalog | docker exec -i "${proxy}" jq -e '
    any(.entries[]; .id == "ha_smoke_meter" and .source == "local" and .filename == "custom.lua")
    and ([.entries[] | select(.filename == "sdm630.lua")] | length == 1
      and .[0].source == "local" and .[0].version == "99.0.0")' >/dev/null
}
custom_drivers_loaded || fail "Core did not load the drivers in /config/drivers"
log "configured Core: /api/health -> 200; custom drivers in /config/drivers loaded, one replacing a shipped driver"
# Exercise the shipped worker as the same unprivileged user as Core.
worker=$(docker exec -u 100:101 "${name}" sh -c 'printf '\''{"type":"handshake"}\n'\'' | /app/optimizer/native/bundle/ftw-solver-linux-$(dpkg --print-architecture)')
[[ "${worker}" == *'"protocol_version":1'* ]] || fail "Energyplan handshake: ${worker}"
log "bundled Energyplan worker answered its handshake"
# Core must restart itself in this bundle even without Supervisor's watchdog.
request /api/restart -X POST >/dev/null
sleep 2
healthy
[[ "$(http /api/health)" == 200 ]] || fail "/api/health after FTW restart"
log "FTW's own restart returned to healthy"
stats() { log "usage ($1): $(docker stats --no-stream --format '{{.CPUPerc}} cpu, {{.MemUsage}}' "${name}"), /data $(docker exec "${name}" du -sh /data | cut -f1)"; }
stats "configured, just started"
sleep "${FTW_SMOKE_SOAK_S:-0}"
stats "after ${FTW_SMOKE_SOAK_S:-0}s"
docker exec "${name}" test -f /data/state.db || log "note: no state.db yet"
docker exec "${name}" ls /data

log "cold backup: stop, tar /data and /config, restore into fresh volumes"
docker stop -t 60 "${name}" >/dev/null
[[ "$(docker inspect -f '{{.State.ExitCode}}' "${name}")" == 0 ]] || fail "clean stop exit code"
t0=$(date +%s.%N)
docker run --rm -v "${vol}:/data:ro" -v "${tmp}:/b" --entrypoint tar "${image}" -C /data -czpf /b/backup.tgz .
docker run --rm -v "${cfg}:/config:ro" -v "${tmp}:/b" --entrypoint tar "${image}" -C /config -czpf /b/config.tgz .
log "cold backup: $(du -h "${tmp}/backup.tgz" | cut -f1) in $(echo "$(date +%s.%N) - ${t0}" | bc | cut -c1-5)s (tar+gzip, Supervisor's own format differs)"
docker rm "${name}" >/dev/null
docker volume create "${vol2}" >/dev/null
docker volume create "${cfg2}" >/dev/null
docker run --rm -v "${vol2}:/data" -v "${tmp}:/b" --entrypoint tar "${image}" -C /data -xzpf /b/backup.tgz
docker run --rm -v "${cfg2}:/config" -v "${tmp}:/b" --entrypoint tar "${image}" -C /config -xzpf /b/config.tgz
# Match a real Supervisor/securetar restore, rather than tar's preserved uid.
docker run --rm -v "${vol2}:/data" --entrypoint sh "${image}" -ec \
  'find -P /data -xdev -exec chown --no-dereference 0:0 {} +; find -P /data -xdev -type f -exec chmod 0644 {} +'
docker run --rm -v "${cfg2}:/config" --entrypoint sh "${image}" -ec   'find -P /config -xdev -exec chown --no-dereference 0:0 {} +; find -P /config -xdev -type f -exec chmod 0644 {} +'
run "${vol2}" "${cfg2}"; healthy
[[ "$(http /api/health)" == 200 ]] || fail "/api/health after restore"
docker exec "${name}" grep -Fxq -- '-- user marker' /config/drivers/custom.lua || fail "user driver lost"
docker exec "${name}" sh -ec 'test "$(stat -c %u:%g /config/drivers/custom.lua)" = 100:101' || fail "restored driver owner"
custom_drivers_loaded || fail "Core did not load the restored custom drivers"
docker exec "${name}" grep -q 'HA smoke' /data/config.yaml || fail "config lost"
docker exec "${name}" sh -ec 'test "$(stat -c %u:%g /data/state.db)" = 100:101; test "$(stat -c %a /data/config.yaml)" = 600'
log "restored: config, custom drivers (loaded by Core) and health intact"

pid="$(docker exec "${name}" sh -c 'for p in /proc/[0-9]*; do [ "$p" = "/proc/$$" ] && continue; tr "\\0" " " <$p/cmdline 2>/dev/null | grep -q -- "/app/ftw -config" && basename $p; done; true' | awk 'NR==1')"
[[ "${pid}" =~ ^[0-9]+$ ]] || fail "Core PID not found"
docker exec "${name}" sh -c "kill -KILL ${pid}"
for _ in $(seq 1 30); do [[ "$(docker inspect -f '{{.State.Running}}' "${name}")" == false ]] && break; sleep 1; done
[[ "$(docker inspect -f '{{.State.Running}}' "${name}")" == false ]] || fail "kept running after Core died"
log "Core death ends the container (exit $(docker inspect -f '{{.State.ExitCode}}' "${name}"))"
log "PASS ${image}"
