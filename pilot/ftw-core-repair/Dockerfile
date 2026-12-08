# syntax=docker/dockerfile:1.7
FROM docker.io/library/golang:1.26-bookworm@sha256:ea47ee45f1284d60f9cc09cb2c3bb4f508c256b640bd8bb30342ff13d1adcb52 AS guest
ARG TARGETARCH=arm64
# Keep the boot inputs and the trusted patch validator tied to reviewed commits.
ARG CORE_BASE=885ff7aceaf25a68dd3f333adfea4ef54a09c39a
ARG REPAIR_WORKER=5e96b6421e942675d1bec336d7752d1c5c33e9f3
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "linux-image-${TARGETARCH}" initramfs-tools e2fsprogs jq util-linux busybox-static \
    && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    mkdir -p /trusted/base; \
    git init /tmp/core; \
    git -C /tmp/core fetch --depth=1 https://github.com/srcfl/ftw.git "${CORE_BASE}" "${REPAIR_WORKER}"; \
    git -C /tmp/core archive "${CORE_BASE}" > /trusted/base.tar; \
    git -C /tmp/core archive "${CORE_BASE}" go/go.mod go/go.sum go/protocol/go.mod go/protocol/go.sum drivers/BUNDLED_SOURCE.json | tar -xf - -C /trusted/base; \
    git -C /tmp/core show "${REPAIR_WORKER}:scripts/core-repair-lab/worker.sh" > /trusted/core-repair-worker; \
    chmod 0555 /trusted/core-repair-worker; \
    printf '%s\n' "${CORE_BASE}" > /trusted/base-commit; \
    pin=/trusted/base/drivers/BUNDLED_SOURCE.json; \
    revision=$(jq -er '.commit | select(test("^[a-f0-9]{40}$"))' "$pin"); \
    jq -e '.repository == "srcfl/device-drivers" and .source_dir == "drivers/lua" and (.drivers | length > 0 and length <= 256 and all(test("^[a-z0-9_-]+$")))' "$pin" >/dev/null; \
    git init /tmp/drivers; \
    git -C /tmp/drivers fetch --depth=1 https://github.com/srcfl/device-drivers.git "$revision"; \
    jq -r '.drivers[]' "$pin" | while read -r name; do \
      git -C /tmp/drivers show "$revision:drivers/lua/$name.lua" > "/trusted/base/drivers/$name.lua"; \
    done; \
    export GOMODCACHE=/opt/ftw-deps GOENV=off GOWORK=off GOTOOLCHAIN=local; \
    cp -R /trusted/base/go /tmp/dependencies; \
    (cd /tmp/dependencies && go mod download all && go mod verify && cd protocol && go mod download all && go mod verify); \
    for lock in go/go.mod go/go.sum go/protocol/go.mod go/protocol/go.sum; do \
      tar -xOf /trusted/base.tar "$lock" | cmp - "/trusted/base/$lock"; \
    done; \
    rm -rf /tmp/core /tmp/drivers /tmp/dependencies
COPY guest-init.sh /usr/local/bin/repair-init
RUN set -eu; \
    chmod 0555 /usr/local/bin/repair-init; \
    mkdir -p /input /work /test-tmp /boot-output; \
    printf '%s\n' virtio_pci virtio_blk ext4 >> /etc/initramfs-tools/modules; \
    kernel=$(find /lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -1); \
    printf "%s\n" RESUME=none > /etc/initramfs-tools/conf.d/resume; \
    update-initramfs -u -k "$kernel"; \
    mv "/boot/vmlinuz-$kernel" /boot-output/kernel; \
    mv "/boot/initrd.img-$kernel" /boot-output/initrd; \
    rm -rf /lib/modules/*

FROM scratch AS rootfs
COPY --from=guest / /
FROM guest AS pack
COPY --from=rootfs / /rootfs/
RUN set -eu; \
    rm -r /rootfs/boot-output; \
    mkdir /packed; \
    size=$(( $(du -sm /rootfs | cut -f1) + 256 )); \
    truncate -s "${size}M" /packed/root.ext4; \
    mke2fs -q -F -t ext4 -m 0 -O '^has_journal' -d /rootfs /packed/root.ext4; \
    mv /boot-output/* /packed/; \
    cp /trusted/base-commit /packed/base-commit; \
    sha256sum /trusted/base.tar | cut -d ' ' -f1 > /packed/archive-sha256; \
    sha256sum /packed/root.ext4 | cut -d ' ' -f1 > /packed/root-sha256

FROM docker.io/library/golang:1.26-bookworm@sha256:ea47ee45f1284d60f9cc09cb2c3bb4f508c256b640bd8bb30342ff13d1adcb52 AS controller
ARG TARGETARCH=arm64
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates e2fsprogs openssl python3 qemu-system-arm util-linux \
    && rm -rf /var/lib/apt/lists/* \
    && rm -rf /usr/local/go
COPY --from=pack /packed/ /opt/ftw-guest/
COPY controller.py /usr/local/lib/ftw-repair/controller.py
ENV PYTHONDONTWRITEBYTECODE=1
ENTRYPOINT ["/usr/bin/python3", "/usr/local/lib/ftw-repair/controller.py"]
