# FTW (beta)

FTW plans your battery, car charging and solar around electricity prices and
controls them, here on your Home Assistant.

> **Next steps**
>
> 1. **Start** the app.
> 2. Choose **Open Web UI**.
> 3. On the **Info** tab, turn on **Show in sidebar**, and **Watchdog** so
>    Home Assistant restarts FTW if it stops answering.
> 4. Follow FTW's setup guide: your home, then your devices.
> 5. For Home Assistant entities, add the **Mosquitto broker** app and the
>    **MQTT** integration Home Assistant offers. FTW finds them by itself.
>
> The rest of this page explains each step.

> **Beta / pilot.** New FTW 0.x on Home Assistant OS. Every FTW beta, and a
> stable newer than the last beta, arrives as an app update, so expect
> frequent updates. You choose when to install them. The alternative is FTW on a
> [separate Linux host](https://github.com/srcfl/ftw/blob/master/docs/native-beta.md)
> plus the [MQTT integration](https://github.com/srcfl/ftw/blob/master/docs/ha-integration.md).

## How it works

Home Assistant downloads a ready image of this app for your CPU (amd64 or
aarch64, for example Home Assistant Green) from GitHub's container registry,
`ghcr.io`. Nothing is built on your device. This repository builds the image
from FTW's release package: it checks the package against the SHA-256 pinned
here and the release's own `.sha256` file, tests the image and signs it, all
before it offers you the version.

**Why host network.** FTW uses Home Assistant's own network so it can search
your home network for inverters, meters and chargers, find devices by their
`.local` names, and let OCPP chargers dial in at Home Assistant's address
(port 8887 by default). Host networking also lowers the app's protection
rating in the store.

## 1. Stop any other FTW

Only one FTW may control a home. If you still run the old 3.x app, also once
named **FTW (beta)** (version 3.x), take a backup, turn off **Start on boot**
and **Watchdog**, and **Stop** it. Its settings and history do not move over.
Stop FTW on any other computer too.

## 2. Install

1. [![Add the repository to Home Assistant](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fsrcfl%2Fhome-assistant-addons)

   Or open **Settings → Apps → Install app → ⋮ → Repositories** and add
   `https://github.com/srcfl/home-assistant-addons`.
2. Open **FTW (beta)** (version 0.x) and choose **Install**. Home Assistant
   downloads the app; wait for the install to finish.
3. Turn on **Watchdog**, so Home Assistant restarts FTW when its health check
   fails, then **Start**. **Start on boot** is on already.
4. The **Log** tab should show `FTW starting`. A new install then shows
   `no config found — starting setup wizard`; a home already set up shows `HTTP API ready`.

## 3. Set up

Choose **Open Web UI** inside Home Assistant. A new install opens FTW's setup
guide, which asks for your home and then your devices. HA's administrator
login manages access; no separate FTW password is needed. This also applies
after updating an existing install with a saved FTW password. Your data stays
in place. Turn on **Show in sidebar** on the app's **Info** tab to open FTW
from Home Assistant's sidebar.

The direct LAN web port is closed. Keep a fixed HA address in your router so
your devices keep finding it.

## 4. FTW app and webapp

In FTW, open **Settings → FTW app** and follow
[Pair with one iPhone](https://github.com/srcfl/ftw/blob/master/docs/pairing.md).
Use the pairing link or the QR. Pairing turns on FTW Cloud and accepts its
[terms](https://ftw.energy/privacy). The phone app then connects through FTW
Cloud, so pairing and the phone app need internet; control runs on your Home
Assistant. The phone needs nothing on your home network. The short code with a
box address does not work in this app, since it needs FTW's own web port,
which this app closes.
If you used the webapp with an older FTW, remove it from the home screen and
pair again.

## 5. FTW in Home Assistant

FTW's values show up as Home Assistant entities over MQTT, with nothing to
type. Add the **Mosquitto broker** app and the **MQTT** integration Home
Assistant then offers. If FTW was already running, restart it once. The app
log shows `Home Assistant's MQTT broker is core-mosquitto:1883`. In FTW,
**Settings → Integrations → Enabled** turns this off, and a broker you set
there wins. FTW Core reads the broker from the app from [srcfl/ftw#2096](https://github.com/srcfl/ftw/pull/2096) on;
older FTW needs the broker typed under **Settings → Integrations**.

## Your own drivers

FTW ships drivers for many devices. You can add your own Lua driver, or your
own copy of a shipped one. FTW's web UI has no file upload: you copy the file
into this app's `drivers` folder with one of Home Assistant's file apps.

### Upload a driver

1. Start the FTW app once. It creates the `drivers` folder when it starts.
2. Install the **Samba share**, **File editor** or **Studio Code Server** app.
   File editor shows only Home Assistant's own configuration until you turn
   off **Enforce basepath** in its configuration.
3. Open `addon_configs`, then the folder whose name ends in `_ftw-0x-beta`,
   then `drivers`. Over Samba that is
   `\\<your Home Assistant>\addon_configs\<…>_ftw-0x-beta\drivers`.
4. Copy the `.lua` file there. The name must end in `.lua`, and the file
   must declare a `DRIVER = { … }` table with an `id` and a `name`.
   FTW skips any other file without saying so.
5. Restart the FTW app from its **Info** tab.
6. In FTW, open **Settings → Devices**. Your driver is listed under
   **Add from catalog**, marked **your own file**. Add a device with it as
   with any shipped driver.

FTW does not watch the folder. Restart the app after you add, change or
remove a file that a device uses.

### Replace a shipped driver

FTW looks for a driver in this folder first, then in the driver versions you
chose, then among its own. A file with the same name as a shipped driver, for
example `sungrow.lua`, therefore replaces that driver for every device that
uses it. FTW updates never overwrite it. To go back, choose **Use FTW's
v… instead** under the device's driver versions, or delete your file and
restart the app.

### Edit a driver in FTW

Under **Settings → Devices**, choose **Source** on a device's driver, then
**Edit and try**. A draft runs for the minutes you pick and then reverts by
itself. **Keep it** saves the draft as your own file in this same `drivers`
folder. FTW keeps drafts in a hidden `.ftw-draft` folder there; leave it in
place.

Everything in `drivers`, including the edits you keep, is part of the app's
Home Assistant backups and comes back when you restore the app. How to write
a driver:
[writing a driver](https://github.com/srcfl/ftw/blob/master/docs/writing-a-driver.md).

Drivers used to live in the app's private `/data/drivers`, which Home
Assistant's file apps cannot open. On its first start with this version the
app moves them to this folder. It leaves an entry in place, and names it in
the log, when it holds a link or when `drivers` already has a different file
with that name.

## Updates and backup

- Updates appear under **Settings → Updates**. Take a backup first if you want
  a way back. `ftw update` does not apply in the app.

### Back up FTW

FTW's settings, history, pairing and keys live in the app's `/data`, and your
own drivers in its `addon_configs` folder. A Home Assistant backup that
includes the FTW (beta) app carries both. FTW's own `ftw backup` command
is not used in the app.

1. Open **Settings → System → Backups** and choose **Backup now**.
2. Back up everything, or make a manual backup with the **FTW (beta)** app
   selected among the apps.
3. FTW stops for a moment while Home Assistant copies it (cold backup), so its
   databases are copied whole. It starts again by itself.
4. Keep a copy somewhere other than this Home Assistant: download the backup,
   or let Home Assistant also store backups on network storage or Home
   Assistant Cloud. A backup on the same disk is lost with that disk.
5. Keep Home Assistant's backup encryption key safe, for example its
   emergency kit from the backup settings. A backup cannot be restored
   without it.

Automatic backups in Home Assistant's backup settings include FTW when they
back up all apps, or when the FTW (beta) app is among the ones you chose.

### Restore FTW

1. Stop any other FTW that controls this home.
2. Open **Settings → System → Backups**, choose the backup and restore it,
   either whole or only the **FTW (beta)** app.
3. Home Assistant puts back the app version from the backup with its data and
   your drivers, and starts it if it was running when the backup was taken.
   On that start the app gives the restored files back to FTW's own user;
   the log may show `FTW: restored data ownership to 100:101`.
4. Open FTW and check that your devices show live values. A newer app version
   than the backup's is offered again under **Settings → Updates**.

## Troubleshooting

| Symptom | What to do |
|---|---|
| Not in the store | Check the repository URL; **⋮ → Check for updates**; reload. |
| Install fails | **Settings → System → Logs → Supervisor**. On a download error, check that Home Assistant can reach `ghcr.io`, then try again. |
| Your driver is not under **Add from catalog** | The file must be in the app's `drivers` folder, end in `.lua` and declare a `DRIVER = { … }` table with an `id` and a `name`. Restart the app after copying it. |
| Web UI does not open | Read the app log. Open it through HA. Ingress port 18099 must be free. |
| FTW app says the box is too old | You run the old 3.x app; install **FTW (beta)** version 0.x from this repository. |

Report app issues [here](https://github.com/srcfl/home-assistant-addons/issues),
FTW issues [here](https://github.com/srcfl/ftw/issues), or ask in
[Discord](https://discord.gg/UK2ygPBu8N) with the app log.
