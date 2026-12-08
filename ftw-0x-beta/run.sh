#!/usr/bin/env bash
# Supervisor wrapper: prepare /data as root, then hand the process to Core.
set -Eeuo pipefail

readonly runtime_uid=100
readonly runtime_gid=101

fail() { printf 'FTW data preparation stopped: %s\n' "$*" >&2; exit 1; }

# Custom Lua drivers. Supervisor mounts this app's own config folder at /config
# (addon_config in config.yaml). Samba, the File editor and Studio Code Server
# show it as addon_configs/<slug>, and it is part of the app's backups. A
# Docker run without that mount keeps them in /data/drivers.
user_drivers=/data/drivers
if awk '$5 == "/config" { found=1 } END { exit !found }' /proc/self/mountinfo; then
  user_drivers=/config/drivers
fi
readonly user_drivers

for dir in /data /data/drivers /data/driver-repository "${user_drivers}"; do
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

if [[ "${user_drivers}" != /data/drivers ]]; then
  install -d -m 0750 "${user_drivers}"

  # Custom drivers used to live in /data/drivers. Move each entry once. It is
  # copied under a name Core never loads and then renamed, so an interrupted
  # boot leaves no half-written driver. An entry that holds a link, or whose
  # name is already taken by a different file, stays behind and is named in
  # the log: Core no longer reads /data/drivers.
  if [[ -d /data/drivers ]]; then
    shopt -s dotglob nullglob
    for entry in /data/drivers/*; do
      name=${entry##*/}
      target="${user_drivers}/${name}"
      partial="${user_drivers}/.ftw-moving-${name}.partial"
      rm -rf -- "${partial}"
      if [[ -e "${target}" || -L "${target}" ]]; then
        if diff -rq --no-dereference -- "${entry}" "${target}" >/dev/null 2>&1; then
          rm -rf -- "${entry}"
        else
          printf 'FTW: left %s in place; %s already has a different one\n' "${entry}" "${user_drivers}" >&2
        fi
        continue
      fi
      if [[ -n "$(find -P "${entry}" \( -type l -o \( -type f -links +1 \) \) -printf x -quit)" ]]; then
        printf 'FTW: left %s in place; it holds a link\n' "${entry}" >&2
        continue
      fi
      if ! { cp -a -- "${entry}" "${partial}" && sync && mv -T -- "${partial}" "${target}"; }; then
        rm -rf -- "${partial}"
        printf 'FTW: could not move %s to %s\n' "${entry}" "${user_drivers}" >&2
        continue
      fi
      rm -rf -- "${entry}"
      printf 'FTW: moved custom driver %s to %s\n' "${name}" "${user_drivers}"
    done
    shopt -u dotglob nullglob
    rmdir -- /data/drivers 2>/dev/null || true
  fi

  # Files added through Samba or an editor belong to root. Core reads them as
  # its own user, and writes them when its driver editor keeps a change. The
  # same refusals as the /data repair above apply before changing owners.
  if ! awk -v dir="${user_drivers}" 'index($5, dir "/") == 1 { found=1 } END { exit found }' /proc/self/mountinfo; then
    fail "${user_drivers} contains a nested mount"
  fi
  [[ -z "$(find -P "${user_drivers}" -xdev -type f -links +1 -printf x -quit)" ]] || \
    fail "${user_drivers} contains a hard link"
  find -P "${user_drivers}" -xdev -exec chown --no-dereference -- "${runtime_uid}:${runtime_gid}" {} +
  find -P "${user_drivers}" -xdev ! -type l -exec chmod u+rwX -- {} +
fi

install -d -o "${runtime_uid}" -g "${runtime_gid}" -m 0750 \
  /data "${user_drivers}" /data/driver-repository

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
  -user-drivers "${user_drivers}" &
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
