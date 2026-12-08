# FTW Core repair companion

The companion runs a proposed Core patch in an offline ARM64 virtual machine.
The FTW app and the agent connection stay separate from the test process.
The guest boots a fixed Core archive and Go toolchain from its own read-only
disk. It receives a patch on another read-only disk, compiles the candidate,
runs its help command and runs the selected test suite. Its third disk carries
a bounded receipt. The guest has no network interface or access to HA data.

This is an unlisted test candidate. The Home Assistant store release requires
an ARM64 Home Assistant OS test and a separate verified image release. Keep
Home Assistant Protection Mode enabled.

## Try it on a test Home Assistant

1. Copy this folder into your local Home Assistant apps folder and rename
   `unlisted.yaml` to `config.yaml`. Reload the local app list. Select
   **FTW Core repair lab**.
2. In the companion's Configuration tab, set a randomly generated token
   of 64 lowercase hexadecimal characters. Start the companion. Its log
   shows the certificate SHA-256 and Home Assistant shows its hostname
   on the app's Info tab.
3. In the FTW app's Configuration tab, enter
   `https://<companion hostname>:18444` as `core_repair_worker_url`,
   the same token as `core_repair_worker_token`, and the certificate
   SHA-256 as `core_repair_worker_cert_sha256`. Restart FTW after saving.
4. Ask a connected assistant with the Core repair tool to stage a patch.
   Review the exact base, patch and test suite in FTW before starting the job.

The initial worker image is built for Core v0.182.0-beta.1 at
`feae28e39b47057f6a5c8ebaa75244c71728f120`. The app and the companion
must agree on the prepared source commit. The guest has two virtual CPUs
and 2.5 GiB of RAM. The companion needs at least 3 GiB available before it
starts a job and runs only one job at a time. A job that
loses its connection or reaches the worker time limit stops and clears its
temporary disks. Keep the token private. The certificate fingerprint
identifies this companion when FTW sends its patch over HTTPS.

If you restore the companion without its certificate, read the new
fingerprint from its log and update the app configuration on FTW.
