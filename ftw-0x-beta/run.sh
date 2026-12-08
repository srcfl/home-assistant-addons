#!/usr/bin/env bash
# Supervisor wrapper: prepare /data as root, then hand the process to Core.
set -Eeuo pipefail

readonly runtime_uid=100
readonly runtime_gid=101

fail() { printf 'FTW data preparation stopped: %s\n' "$*" >&2; exit 1; }

for dir in /data /data/drivers /data/driver-repository; do
  [[ ! -L "${dir}" ]] || fail "${dir} must not be a link"
done

# Supervisor's securetar restore writes files as root, with mode 0644.
# Repair a restored data tree before dropping privileges. A normal boot does
# not walk history. Refuse nested mounts and hard links before changing owners;
# find -P and chown --no-dereference never follow symbolic links.
for file in config.yaml state.db history.db applink.json nova.key webpush.key; do
  if [[ -f "/data/${file}" && ! -L "/data/${file}" ]] && \
    [[ "$(stat -c %u "/data/${file}")" == 0 ]]; then
    if ! awk '$5 ~ /^\/data\// { found=1 } END { exit found }' /proc/self/mountinfo; then
      fail '/data contains a nested mount'
    fi
    [[ -z "$(find -P /data -xdev -type f -links +1 -printf x -quit)" ]] || \
      fail '/data contains a hard link'
    find -P /data -xdev -exec chown --no-dereference -- "${runtime_uid}:${runtime_gid}" {} +
    printf 'FTW: restored data ownership to %s:%s\n' "${runtime_uid}" "${runtime_gid}"
    break
  fi
done

# Settings, keys and databases contain credentials. Do not follow links or
# alter history files below /data while restoring these top-level modes.
find -P /data -maxdepth 1 -type f \( -name config.yaml -o -name '*.key' \
  -o -name applink.json -o -name '*.db' -o -name '*.db-wal' -o -name '*.db-shm' \) \
  -exec chmod 0600 -- {} +

install -d -o "${runtime_uid}" -g "${runtime_gid}" -m 0750 \
  /data /data/drivers /data/driver-repository

# These values also exist in config.yaml and the image. Export them here so an
# injected environment cannot turn self-update on or make Core present itself
# as anything but the Home Assistant bundle.
export FTW_SELFUPDATE_ENABLED=0
export FTW_BUNDLE=home_assistant_addon
# Core then answers only Home Assistant's ingress, on port 18099, and uses
# Home Assistant's login.
export FTW_HA_INGRESS=1

# shellcheck source=/dev/null
source /usr/local/bin/mqtt-service.sh
export_home_assistant_mqtt

# Only a configured Home Assistant operator can pair the separate repair worker.
unset FTW_CORE_REPAIR_WORKER_URL FTW_CORE_REPAIR_WORKER_TOKEN FTW_CORE_REPAIR_WORKER_CERT_SHA256
if [[ -f /data/options.json && ! -L /data/options.json ]]; then
  repair_pair=$(jq -er '
    [.core_repair_worker_url, .core_repair_worker_token, .core_repair_worker_cert_sha256]
    | select(all(.[]; type == "string"))
    | select(.[0] | test("^https://[a-zA-Z0-9._-]+:18444$"))
    | select(all(.[1:][]; test("^[a-f0-9]{64}$")))
    | @tsv
  ' /data/options.json 2>/dev/null) || repair_pair=
  if [[ -n "${repair_pair}" ]]; then
    IFS=$'\t' read -r FTW_CORE_REPAIR_WORKER_URL FTW_CORE_REPAIR_WORKER_TOKEN FTW_CORE_REPAIR_WORKER_CERT_SHA256 <<< "${repair_pair}"
    export FTW_CORE_REPAIR_WORKER_URL FTW_CORE_REPAIR_WORKER_TOKEN FTW_CORE_REPAIR_WORKER_CERT_SHA256
  fi
  unset repair_pair
fi

record_core_exit() {
  local status=$1 release observed report
  # Shell wait encodes signals above 128 and launch errors as 126 or 127.
  # Only report observed nonzero process exits below those ranges.
  (( status > 0 && status <= 125 )) || return 0
  release=$(jq -er '.version | strings | select(test("^v[0-9]{1,6}\\.[0-9]{1,6}\\.[0-9]{1,6}(-beta\\.[0-9]{1,6})?$"))' \
    /app/release-version.json 2>/dev/null) || return 0
  observed=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 0
  report=$(jq -cn --arg release "$release" --arg observed "$observed" --argjson exit "$status" \
    '{schema:1,platform:"home_assistant",kind:"process_exit",release:$release,observed_at:$observed,exit_code:$exit}') || return 0
  printf 'FTW_BOOT_INCIDENT %s\n' "$report" >&2
  # Write as the service account. /data belongs to that account.
  # shellcheck disable=SC2016
  if ! setpriv --reuid="${runtime_uid}" --regid="${runtime_gid}" --clear-groups -- /bin/bash -ceu '
    umask 077
    receipt=$(mktemp /data/.boot-incident-XXXXXX)
    trap "rm -f -- \"\$receipt\"" EXIT
    printf "%s\n" "$1" > "$receipt"
    sync "$receipt"
    mv -fT -- "$receipt" /data/boot-incident.json
    sync /data
  ' ftw-boot-incident "$report"; then
    printf 'FTW could not save the local boot observation.\n' >&2
  fi
}

core_pid=
stop_signal=
forward_core_signal() {
  stop_signal=$1
  if [[ -n "$core_pid" ]]; then
    kill -s "$stop_signal" "$core_pid" 2>/dev/null || true
  fi
}
trap 'forward_core_signal TERM' TERM
trap 'forward_core_signal INT' INT

setpriv --reuid="${runtime_uid}" --regid="${runtime_gid}" --clear-groups -- \
  /app/ftw \
  -config /data/config.yaml \
  -web /app/web \
  -drivers /app/drivers \
  -user-drivers /data/drivers &
core_pid=$!
if [[ -n "$stop_signal" ]]; then
  forward_core_signal "$stop_signal"
fi

status=0
wait "$core_pid" || status=$?
if [[ -n "$stop_signal" ]]; then
  # Bash can interrupt wait when it forwards the stop. Give Core its exit.
  if kill -0 "$core_pid" 2>/dev/null; then
    status=0
    wait "$core_pid" || status=$?
  fi
else
  record_core_exit "$status"
fi
exit "$status"
