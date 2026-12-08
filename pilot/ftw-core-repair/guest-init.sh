#!/bin/bash
set -euo pipefail
export PATH=/usr/local/go/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset SUPERVISOR_TOKEN HASSIO_TOKEN
umask 022
# QEMU gives the guest no NIC, no host devices and exactly three virtual disks.
# The receipt disk is separate from application stdout and never writable by
# the unprivileged users that build or execute the candidate.
mount -t tmpfs -o mode=1777,nosuid,nodev,size=2048m none /work
mount -t tmpfs -o mode=1777,nosuid,nodev,noexec,size=128m none /tmp
mount -t tmpfs -o mode=0700,uid=10002,gid=10002,nosuid,nodev,size=1280m none /test-tmp
mount -o ro,nosuid,nodev,noexec /dev/vdb /input
chmod 0600 /dev/vdc
trap '/bin/busybox poweroff -f' EXIT

# Give the fixed tests localhost sockets without attaching a virtual NIC.
[[ -d /sys/class/net/lo ]] || mount -t sysfs -o ro,nosuid,nodev,noexec none /sys
interfaces=(/sys/class/net/*)
[[ ${#interfaces[@]} = 1 && ${interfaces[0]} = /sys/class/net/lo ]]
/bin/busybox ip link set dev lo up
/bin/busybox ip addr show dev lo | grep -F 'inet 127.0.0.1/8' >/dev/null

begin_phase() {
    local uid=$1
    shift
    setpriv --reuid "$uid" --regid "$uid" --clear-groups --no-new-privs \
        --bounding-set=-all --inh-caps=-all --ambient-caps=-all \
        /trusted/core-repair-worker "$@"
}

emit_receipt() {
    printf '%s %s %s %s\n' "$1" "$2" "$3" "${4:--}" |
        dd of=/dev/vdc bs=512 count=1 conv=sync,fsync status=none
}

# The patch validator runs as a separate user. All three untrusted stages
# lack privilege and use the exact same fixed suites as the Linux lab.
base=$(cat /trusted/base-commit)
request_base=$(cat /input/base)
suite=$(cat /input/suite)
if [[ $base != "$request_base" ]]; then
    emit_receipt stopped prepare 2
    exit 0
fi
case "$suite" in core|api|drivers|control) ;; *) emit_receipt stopped prepare 2; exit 0 ;; esac

# Reuse the trusted worker's standard input location.
mount --bind /trusted/base.tar /input/base.tar
code=0
begin_phase 10001 apply || code=$?
if [[ $code != 0 ]]; then
    emit_receipt failed apply "$code"
    exit 0
fi
begin_phase 10002 build || code=$?
if [[ $code != 0 ]]; then
    emit_receipt failed build "$code"
    exit 0
fi
candidate=$(begin_phase 10003 startup) || code=$?
if [[ $code != 0 || ! $candidate =~ ^[a-f0-9]{64}$ ]]; then
    (( code != 0 )) || code=1
    emit_receipt failed startup "$code"
    exit 0
fi
begin_phase 10002 test "$suite" || code=$?
if [[ $code != 0 ]]; then
    emit_receipt failed test "$code" "$candidate"
else
    emit_receipt passed complete 0 "$candidate"
fi
