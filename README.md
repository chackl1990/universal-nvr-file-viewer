# Universal NVR File Viewer

**Feel like you have a hundred different camera systems, but somehow they all manage to save recordings to your NAS?**

Browse and play all those recordings in one viewer. Point it at each camera’s folder over SMB or NFS, set the filename pattern, and you’re ready to go.

This Ruby application reads SMB 2/3 and NFS 3 or 4.0 shares directly from Docker. **Access is read-only.** The native file reader needs no write permissions on the NAS, camera share mounts or privileged containers. Original recordings stay on the file server.

Search the archive by filename and filter by camera, date or file type. Play recordings in sequence, seek within supported files and optionally let viewers download originals. Each camera defaults to original playback. You can enable FFmpeg conversion separately for cameras that need it. A fresh installation has no users, sample cameras or default password.

[Quick start on the LAN](#quick-start-on-the-lan) · [Upgrade an existing installation](#upgrade-an-existing-installation) · [Container diagram](docs/container.svg)

## Screenshots and architecture

![Recordings on desktop with four camera previews for today and three earlier days collapsed](docs/screenshots/recordings.png)

[Mobile archive](docs/screenshots/recordings-mobile.png) · [Video player](docs/screenshots/player.png) · [Camera list](docs/screenshots/cameras.png) · [NFS camera settings](docs/screenshots/camera-settings.png)

**AI assistance** — Developers used AI to help write and test the code, create the SVG diagram and capture the screenshots in Chromium. The screenshots show the actual viewer with simulated data and AI-generated camera images. They contain no private recordings.

### Container architecture

![Puma serves the Ruby application over HTTP. The native reader accesses the NAS, and FFmpeg handles previews and optional conversion.](docs/container.svg)

One container runs the Ruby app directly on Puma. The app keeps the recording index in memory, starts read-only NAS readers as needed and streams original files from the NAS. Only previews and application data persist under `./data` on the host. See [Landlock profiles](docs/landlock.md) and [read-only storage](docs/storage.md).

## Quick start on the LAN

Follow these steps for a **new Linux installation**. If you already have accounts or camera settings, go to [Upgrade an existing installation](#upgrade-an-existing-installation).

Open **`http://<server-ip>:3000/setup`** using the LAN address of your Docker host. See [LAN address examples](#3-configure-the-lan-address) or [change the IP address after installation](#change-the-ip-address-after-installation).

**Use direct HTTP only on an isolated, trusted network.** Anyone who can monitor the connection can read session cookies and video streams. An active attacker can also replace the sign-in page. For access across other networks, [terminate HTTPS at a trusted reverse proxy](docs/http.md#trusted-reverse-proxies) and protect the HTTP connection to Puma.

### 1. Check the Docker host

Use a Linux host with a stable private IP address, Docker Engine and Docker Compose **v2.24.4 or newer**. Install [Docker Engine and the Compose plugin](https://docs.docker.com/engine/install/) for your distribution if necessary. The host scripts require Bash and `flock` from `util-linux`. The HTTP check below uses `curl`. Use a modern browser with JavaScript enabled. Playback and downloads also work when service workers are unavailable.

Run these commands on the Docker host using an account authorized to manage Docker.

```sh
docker version
docker compose version
bash --version
flock --version
ip -brief address
```

Check that Docker reports a running server. Use the same Docker daemon and context throughout installation and upgrades. If your host requires administrator privileges to access Docker, use `sudo bash install.sh` for installation, `sudo bash upgrade.sh` for upgrades and `sudo docker compose` for Compose commands. For rootless Docker, run everything as the owner of the Docker daemon.

Identify the LAN address that other devices can reach. The host needs Internet access for the image build and network access to the NAS for playback. Prepare a dedicated read-only NAS account or export restricted to the camera folders.

### 2. Get the project

**With Git**, clone the repository and enter the project directory.

```sh
git clone https://github.com/chackl1990/universal-nvr-file-viewer.git
cd universal-nvr-file-viewer
```

**With a ZIP**, extract the entire source archive on the Linux host, including hidden files. After downloading the [GitHub main branch ZIP](https://github.com/chackl1990/universal-nvr-file-viewer/archive/refs/heads/main.zip), use the following commands. Adjust the archive name if your browser saved it under another name.

```sh
unzip universal-nvr-file-viewer-main.zip
cd universal-nvr-file-viewer-main
```

For a release ZIP, use the actual filename and extracted directory. Choose a permanent location on a local Linux filesystem that supports Unix ownership, permissions and file locks. Keep the checkout on the Docker host. Use a regular `.env` file and a real `data` directory because the scripts reject symlinks for both. The installer will store private application data next to the Compose file.

Run the remaining host commands from the project root. Keep this layout when moving or updating the installation.

| Path | Purpose |
| --- | --- |
| [`compose.yaml`](compose.yaml) | Defines the service and builds the image using [`dockerbuild/Dockerfile`](dockerbuild/Dockerfile) |
| [`install.sh`](install.sh) and [`upgrade.sh`](upgrade.sh) | First installation and upgrades |
| [`.env.example`](.env.example) and `.env` | Example configuration and your local settings |
| `app/bin`, `app/lib`, `app/public`, `app/test` | Application commands, Ruby and native code, browser assets and tests |
| `dockerbuild/` | Image build files, host data preparation and [offline maintenance](dockerbuild/compose.maintenance.yaml) |
| `docs/` | Administration and deployment guides |
| `data/` | Private host directories created automatically by the scripts |

### 3. Configure the LAN address

Create `.env` next to `compose.yaml` and open it in a text editor. The following command preserves an existing file.

```sh
cp -n .env.example .env
```

Set **`NVR_BIND`** to one IPv4 address assigned to the Docker host. If `ip -brief address` shows `192.168.1.50/24` on its LAN interface, omit the `/24` and use these settings for direct access.

```dotenv
NVR_BIND=192.168.1.50
NVR_PORT=3000
NVR_TRUSTED_PROXIES=
NVR_LANDLOCK=required
```

These addresses are examples. Use the row that matches your server or substitute its actual address.

| Docker host (`NVR_BIND`) | First setup | Sign in |
| --- | --- | --- |
| `192.168.1.50` | `http://192.168.1.50:3000/setup` | `http://192.168.1.50:3000/` |
| `192.168.178.20` | `http://192.168.178.20:3000/setup` | `http://192.168.178.20:3000/` |
| `10.20.30.40` | `http://10.20.30.40:3000/setup` | `http://10.20.30.40:3000/` |
| `172.16.5.20` | `http://172.16.5.20:3000/setup` | `http://172.16.5.20:3000/` |

- **Address and port.** Compose publishes `NVR_PORT` on `NVR_BIND`. If you change the port, use the new number in the URLs above.
- **Optional DNS name.** Point the name at the Docker host. Keep `NVR_BIND` set to the host IP. You can then open a URL such as `http://camera.home.arpa:3000/setup`. No hostname setting is needed.
- **Firewall.** Allow the selected TCP port only from intended clients. The viewer uses HTTP/1.1 and WebSockets on the same port.
- **Direct clients.** Leave `NVR_TRUSTED_PROXIES=` empty. Adding your PC or LAN here makes the app expect forwarding headers from ordinary browsers.
- **External reverse proxy.** Use an HTTP upstream such as `http://192.168.1.50:3000`. Preserve `Host` and `Origin`, forward WebSocket upgrades and configure [trusted proxy addresses and headers](docs/http.md#trusted-reverse-proxies).

### 4. Install and start the viewer

**Use the installer only for a fresh installation.** If the host already has an installation or legacy Docker volumes, use the [upgrade procedure](#upgrade-an-existing-installation) instead. Leave `./data` absent or empty. The installer creates its private subdirectories automatically.

Check both Compose files, then run the installer. Invoking Bash explicitly works even if ZIP extraction removed the executable bit.

```sh
docker compose config --quiet
docker compose -f compose.yaml -f dockerbuild/compose.maintenance.yaml config --quiet
bash install.sh
```

If the build needs a local certificate authority, supply the absolute path to a trusted PEM CA bundle with `NVR_BUILD_CA=/path/to/ca-bundle.pem bash install.sh`. The same option applies to `upgrade.sh`. This bundle is for build-time HTTPS connections.

The script builds the image and checks the configured port, trusted proxy list and Landlock web profile. It prepares [the host data directories](#private-data-on-the-host) and initializes the installation in a temporary container with networking disabled. Initialization creates the installation marker, encryption key and initial state. The script waits up to 180 seconds for the normal service to become healthy and prints the command for requesting the setup token. Wait until step 7 to request the token itself.

### 5. Verify the service and Landlock

```sh
docker compose ps
docker compose exec -T app /app/bin/probe
docker compose exec -T app /app/bin/landlock --abi
```

The service should report `healthy`. The health check requests `/ready` over HTTP from inside the container to verify Puma and the Ruby workers. This endpoint accepts only loopback connections. It exits silently on success. Docker checks every three seconds during startup and once a minute after startup. Three consecutive failures mark the container unhealthy. If startup fails, inspect `docker compose logs --tail=100 app` and [troubleshoot the installation](#troubleshooting).

The last command reports the Landlock ABI available inside the container. If the installer stopped after building the image, you can check the ABI without mounting application data.

```sh
docker run --rm --network none nvrviewer:local /app/bin/landlock --abi
```

| Result | Next step |
| --- | --- |
| 3 or higher | Keep `NVR_LANDLOCK=required`. Confirm that the service starts and shows the active ABI under **System** after sign-in. |
| 0, 1 or 2 | The default service refuses to start. Choose a host kernel and runtime with ABI 3 or newer. |
| Error or exit code 125 | Check the host security policy and runtime logs. Resolve the cause before continuing. |

For an isolated compatibility test on an unsupported kernel, explicitly set `NVR_LANDLOCK=auto` in `.env`. **This permits startup without Landlock process isolation on ABI 0–2.** On supported kernels, `auto` still enforces the profiles. A failed rule installation stops startup in either mode. See [host requirements and compatibility mode](docs/landlock.md#check-the-deployment-host).

### 6. Check HTTP access

Run this command on a client in the private network. Substitute your Docker host address and port for direct HTTP, or use your proxy’s HTTPS URL with the same `/setup` path.

```sh
curl --fail --show-error --silent --output /dev/null --write-out '%{http_code}\n' http://192.168.1.50:3000/setup
```

On a fresh installation the response should be `200`. Open the **[first setup URL from step 3](#3-configure-the-lan-address)** in the browser. Use `http://` for a direct connection. For an HTTPS proxy, use the same proxy URL you tested and verify the certificate before entering the token. See [HTTP and reverse proxies](docs/http.md) if the page fails to load.

### 7. Create the first administrator

With the setup form open, request a token in a private terminal. **Choose one of these commands.** Each new request replaces the previous token.

On the Docker host, from the project directory, run the following command.

```sh
docker compose exec app ruby /app/bin/appctl setup-token
```

If you are already in the **running app container’s shell**, for example through a NAS container console, run this command instead.

```sh
ruby /app/bin/appctl setup-token
```

Invoking Ruby explicitly also works when the script lacks execute permission. The token comes from the running service’s private socket. It is valid once, expires after ten minutes and becomes invalid on restart. Keep it out of logs and messages.

Enter the token in **Setup token**, choose a username and an IANA time zone such as `Europe/Vienna`, then enter a new password of **10 to 256 characters** twice. Use a unique password. Predictable passwords and simple repeated patterns are rejected. After setup, remove `/setup` from the URL and sign in. Set up two-factor authentication under **My account** and store the recovery codes securely. Check the active Landlock ABI under **System**.

### 8. Connect and test a camera

1. Open **Cameras → Add camera**. Choose SMB or NFS and give the camera a unique name.
2. Enter the server, share or export, and relative folder separately. For example, use SMB server `nas.lan`, share `Cameras` and folder `Garden/North`. Supply the read-only credentials. For NFS, see [Storage access](docs/storage.md) and [Synology DSM permissions](docs/storage.md#synology-dsm-and-nfs-permission-errors).
3. For a recording such as `Garden/North/20261005/063606.mp4`, enter `%Y%m%d/%H%M%S` as the pattern and `mp4` as the extension. Select the camera’s clock and time zone.
4. Select **Test connection and timestamp**. Verify that the sample file and time are correct, then select **Save**. The test itself leaves the settings unchanged.
5. Open the archive, wait for the first scan, and play a recording. Confirm the date, thumbnail and playback. Repeat for each camera. Use [Cameras and time zones](#cameras-and-time-zones) for other filename layouts.

## Change the IP address after installation

For an existing installation using `./data`, update `NVR_BIND` in `.env` to the new host IP. For direct IP access, leave `NVR_TRUSTED_PROXIES=` empty. If you use a DNS name, update its DNS record. Keep the existing `./data` directory and run these commands from the project root.

```sh
docker compose config --quiet
docker compose up -d --force-recreate --wait app
docker compose port app 3000
```

Replace `3000` in the last command if you use a custom `NVR_PORT`. Open `http://` followed by the printed address and port, then sign in with your existing account. If the old address still appears, check for exported shell variables overriding `.env`.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Cannot bind the address or port | Confirm `NVR_BIND` appears in `ip -brief address`. Check for a port conflict and allow the selected TCP port from the intended client. |
| Blank page, 502 or disconnected WebSocket behind a proxy | Use HTTP on the upstream port. Check [forwarded headers and WebSocket upgrades](docs/http.md#trusted-reverse-proxies). |
| A red “Checking your details…” message flashes during successful sign-in | [Upgrade the running container](#upgrade-an-existing-installation) and reload the sign-in page. In the browser’s Network tab, look for `login.js?v=…`. If you still see the old script, clear any cached viewer pages and scripts at the proxy and disable caching for the viewer. |
| Both `/` and `/setup` return 403 | For direct access, clear `NVR_TRUSTED_PROXIES`, remove legacy `NVR_TRUSTED_PROXY` and check shell overrides. Run `docker compose up -d --force-recreate --wait app` to apply the change. See [Fix a 403 on both pages](docs/http.md#fix-a-403-on-both-pages). |
| Browser attempts HTTPS on port 3000 | Check the URL with `curl` as in [step 6](#6-check-http-access). Review saved bookmarks and browser HTTPS policies. Use a separate LAN hostname or an HTTPS proxy if the old hostname requires HTTPS. |
| Token unavailable, invalid or expired | Check `docker compose ps`. Use the running app container and request a fresh token. Only the newest token works. After setup, use `/` to sign in or follow [local recovery](docs/auth.md). |
| Permission denied when requesting a token | Use the explicit Ruby command in step 7. Check access to the Docker daemon on the host and use the app’s configured user in the container. |
| Installer or upgrade is already running | Wait for the other process to finish. Both scripts use `flock` to serialize changes. |
| Installation stopped midway | Inspect the first error. If initialization completed, correct the startup issue and run `bash upgrade.sh` to validate and reuse that installation. If no state was created and the target is still empty, correct the error and retry the installer. Preserve partial data for diagnosis. |
| Missing state or key | Verify the project directory, Docker context and matching `./data/state`, `./data/config` and `./data/keys`. Restore a consistent snapshot if needed. Never initialize over existing data. |
| Data preparation fails | Check disk space, ownership and permissions. Keep the private directories free of symbolic links, hard links and unrelated files. Avoid recursive permission changes. |
| Playback asks for an active service worker or the browser cannot find a download | Upgrade the viewer and hard-reload the tab. Direct HTTP playback and downloads use session-bound streams. Forward `/stream/*`, `/challenge` and `/request` to Puma and disable proxy caching. |
| Playback fails for one camera | Check **Cameras → Edit → Playback**, try **Compatibility mode** in the player and review [container logs](docs/logging.md). |
| No recordings or incorrect times | Check NAS permissions, protocol version, folder, extension list, filename pattern and time zone. Repeat **Test connection and timestamp**. |

## Upgrade an existing installation

Run `upgrade.sh` from the **updated project directory**. It preserves existing data and never initializes a new installation.

### 1. Prepare for the upgrade

Record your current release, Docker context and Compose project name. Preserve `.env` and take a consistent snapshot with the existing version before replacing files. For an installation already using `./data`, follow [Backup and recovery](#backup-and-recovery). For a legacy installation, use the backup commands included with that version and snapshot its named volumes with the service stopped. Keep the previous source or release package for recovery.

**Switching from direct HTTPS.** Puma serves plain HTTP on the configured TCP port. Before restarting, restrict access to the trusted LAN or proxy. Change existing proxy upstreams to `http://`, keep client-facing HTTPS at the proxy if applicable and close any old UDP firewall rule for the viewer. Keep any old certificate directories and volumes private for rollback. The app no longer mounts or manages them. See [migration notes](docs/http.md#upgrading-from-https).

Keep the same project name throughout. The default is `nvrviewer`. If you previously used a custom `-p` name, set `COMPOSE_PROJECT_NAME` to that value for the script and subsequent Compose commands. Use the same Docker daemon that owns the existing deployment.

### 2. Update the source files

- **Git installation.** Review `git status`, preserve your local changes and run `git pull --ff-only` on your deployment branch.
- **ZIP installation.** Extract the release into a temporary directory and check its contents. Replace the old `app/`, `dockerbuild/` and `docs/` directories as units so obsolete scripts stay out of the new image. Update the root project files, including `.env.example`. Preserve the existing `.env` and the entire `./data` directory. Avoid synchronization options that delete files missing from the archive.

Compare `.env` with the new `.env.example` and review the LAN and Landlock settings. For a first migration from named volumes, leave `./data` absent or completely empty until the upgrade script runs.

### 3. Run the upgrade

```sh
bash upgrade.sh
docker compose ps
docker compose exec -T app /app/bin/probe
```

The script builds and checks the new image before stopping the old service. It adds the private `./data/logs` directory to installations that predate file logging. Run the script even when daily logging is disabled. It checks the existing installation, creates and verifies an offline backup, then starts the new service and waits up to 180 seconds for it to become healthy. It refuses to stop a container using a different data path from the one selected for this upgrade.

**Migration from named volumes.** If the host data directory is empty, the script can migrate the previous project’s volumes. With the default project name these are `nvrviewer_data`, `nvrviewer_config`, `nvrviewer_keys` and `nvrviewer_backups`. The data, configuration and key volumes are required. The migration mounts the old volumes read-only, copies the files into a temporary directory on the host and verifies the installation before moving files into place. The old volumes remain intact. Allow enough space for the copied files and the backup. Keep the originals until you have verified the new deployment and its backups.

### 4. Verify or recover

Hard-reload open tabs once after upgrading to replace older player scripts. When switching to HTTP, update bookmarks. Browsers keep old `Secure` cookies off HTTP connections. You can remove these cookies from the site settings. Sign in with an existing account and check the cameras, playback, permissions and active Landlock ABI. Verify that new thumbnails appear under `./data/cams`.

If the upgrade stops, inspect the first error, `docker compose ps --all` and `docker compose logs --tail=100 app`.

- **Build or preflight failure.** The script has not stopped the existing service. Correct the error and retry.
- **Data preparation or backup failure.** If the script stopped a running container, it attempts to restart that container. Check which installation is active before making changes. Preserve the original volumes and any copied data. Check the project name, available disk space and permissions. Never merge partial data trees or run `install.sh` as a repair step.
- **New service fails to start.** Keep `./data` intact. Correct the configuration or host issue and retry `bash upgrade.sh`. Automatic restart of the previous container ends before Compose replaces it.
- **Rollback.** Restrict network access and stop the new service. Restore the previous release with its matching snapshot or retained legacy volumes. Changes made after migration exist only in the new host directories. Never run two writers against the same installation.

For migration from the PHP application, configure camera folders and permissions again in the new interface. PHP sessions, password files and private previews are excluded from migration.

## Cameras and time zones

Give each camera a unique name. Use a dedicated read-only account or a read-only export on the NAS. The reader needs permission to list and traverse directories. It scans the camera folder recursively and matches relative paths against the camera's filename pattern. See [Storage access](docs/storage.md) for protocol versions, UID/GID settings and network permissions.

| File relative to the camera folder | Pattern without extension | File types |
| --- | --- | --- |
| `20261005/063606.mp4` | `%Y%m%d/%H%M%S` | `mp4,mkv` |
| `Entrance_2026-10-05_06-36-06.mkv` | `Entrance_%Y-%m-%d_%H-%M-%S` | `mkv` |
| `2026/10/05/06_36_06.mp4` | `%Y/%m/%d/%H_%M_%S` | `mp4` |

Include each date and time component exactly once. Use four digits for the year and two for every other component. Other characters match literally. Extensions are case-insensitive. Files with unrecognized timestamps appear as **Unknown date** when the date filter is empty.

**Time in filename** defaults to **Local time**. New cameras inherit your account time zone. You can choose a different IANA time zone such as `Europe/Berlin`, or select **UTC** if the camera writes UTC timestamps.

For example, a viewer in `Europe/Vienna` sees `20261005/063606.mp4` at 06:36:06 if the camera uses Vienna time, or at 08:36:06 if the camera uses UTC. Date filters also use the viewer's time zone. A local time skipped during the spring daylight saving change appears as **Unknown date**. During the repeated autumn hour the viewer uses the first occurrence because the filename carries no UTC offset.

## Previews and playback

**Recordings** lists videos from all selected cameras, newest first. Each heading uses your account’s calendar date. Today and yesterday have the suffixes **(Today)** and **(Yesterday)**. Select a heading to collapse or expand that day. Collapsed days stay closed as more recordings load and during live updates. Reloading the browser tab expands all days.

The viewer appends up to 24 recordings as you approach the bottom. You can also use **Load more**. A day that spans multiple batches keeps a single heading. Files without a recognized date appear last.

The viewer scans the NAS every 30 minutes. Use **Refresh** to request an earlier scan. Once a scan finds a new recording, [live updates](docs/live.md) normally refresh the visible list within six seconds over an active WebSocket connection. The viewer keeps your filters and waits until you close the player or editor. It requests only missing previews close to the visible area in expanded groups.

Under **Cameras → Edit → Playback**, choose the default for each camera.

- **Original stream (no conversion)** is the default for new and existing cameras, including MKV. The browser receives the original bytes with range support for seeking. Playback depends on the browser’s container and codec support. The viewer never starts a conversion based on the file extension or a playback failure.
- **Compatibility mode (FFmpeg)** streams H.264 and optional AAC in fragmented MP4. Use this for cameras your browser cannot decode. The player buttons **Compatibility mode** and **Play original** switch only the current recording. Conversion supports one stream at a time for up to an hour without seeking. Changing the camera’s playback preference alone preserves existing JPEGs.

The viewer reads video bytes directly from the read-only NAS share. It creates no video files in `/tmp` or `/data`, and the page never assembles a complete video in JavaScript. The reader, decoder and browser use streaming buffers. In the player, **Download original** saves the unchanged recording with its original filename, even during compatibility playback. The button requires download permission. The server allows four simultaneous transfers and verifies permissions for each block. Users with playback access can still capture the video they receive.

On a LAN HTTP connection, the browser plays video directly from a session-bound stream. In a secure browser context, an active service worker can also handle playback over the encrypted message channel. Downloads always use the native stream. The temporary URL is valid only for the current session, IP, recording and operation. It expires after 90 seconds for starting a download or one hour for playback and seeking. If it expires, reopen the recording. No file server path or NAS credential appears in the URL.

### JPEG previews

- Scans run at startup, after camera changes, when you open or refresh the archive, and every 30 minutes. The browser can be closed. The viewer combines repeat scans within 30 seconds. Each scheduled scan checks every indexed recording and retries failures. Opening the archive leaves the next scheduled check in place. A single background worker prioritizes missing previews for visible recordings.
- The app saves private JPEGs in `/data/cams/<camera-name>/previews/<recording-id>.jpg`. The longer edge is at most 640 pixels, typically 640 × 360 for 16:9 video. Smaller recordings keep their original resolution. A change to file size, modification time or camera source settings triggers a new preview. Completed scans remove stale previews.
- FFmpeg samples every 500 ms. If no normally lit frame is available, the worker selects the brightest dark sample with visible content and lifts shadows in the JPEG. The original video stays unchanged. Completely black or undecodable recordings are retried every 30 minutes. See [Frame checks and limits](docs/thumbnail.md).

## Administration and deployment

[Accounts, TOTP, IP rules and recovery](docs/auth.md) · [WebSockets and edit locks](docs/live.md) · [Container logs](docs/logging.md) · [HTTP and reverse proxies](docs/http.md) · [App-Base v22 review](docs/app-base.md)

| Variable in `.env` | Default | Purpose |
| --- | --- | --- |
| `NVR_BIND` | See [`.env.example`](.env.example) | [Docker host LAN address](#3-configure-the-lan-address) |
| `NVR_PORT` | `3000` | TCP port for HTTP and WebSockets on the host and in the container |
| `NVR_TRUSTED_PROXIES` | Empty | Comma-separated [trusted proxy IPs or CIDRs](docs/http.md#trusted-reverse-proxies), e.g. `192.168.1.5,172.16.8.0/28,fd42:20::/64` |
| `NVR_LANDLOCK` | `required` | Require Landlock enforcement. Explicit `auto` permits operation without Landlock on unsupported kernels. |
| `NVR_MAX_FILES` | `50000` | Maximum recordings indexed per camera, up to 64 cameras. Allow enough RAM for the index. |
| `NVR_THUMBNAIL_TIMEOUT` | `300` | Seconds per FFmpeg preview run, from 1 to 3600 |
| `NVR_LOG_LEVEL` | `warn` | Minimum severity. Choose `debug`, `info`, `warn`, `error` or `critical`. Docker only shows warnings, errors and critical events. |
| `NVR_LOG_FILE` | `false` | Enable daily UTC logs in `./data/logs/YYYY-MM-DD.log` with gzip rotation at midnight |
| `NVR_LOG_RETENTION_DAYS` | `30` | Days to keep [daily logs and archives](docs/logging.md), including today. Only active when file logging is enabled. |
| `NVR_DAILY_WRITE_MIB` | `1024` | Daily process write volume in MiB that triggers a warning on the System page |

Apply changes with `docker compose up -d --wait app`. The old `NVR_TEMP_BYTES` setting can be removed from existing installations. One conversion and one preview can run concurrently. Restrict the storage servers and camera network to trusted systems. NaCl Box message encryption relies on trusted delivery of the scripts and public key.

### Idle resource use

The viewer keeps its recording index in RAM. Each scan still checks the NAS listing and validates the JPEGs. Unchanged recordings reuse their existing metadata. The scanner and preview worker sleep between jobs. Missing or damaged previews can keep FFmpeg busy even when no browser is open.

After a quiet interval with no open tabs or active transfers, the next health check releases cached search results. Ruby can then return unused memory to Linux. This cleanup runs once after activity and uses the existing health check timer. It leaves the recording index and all valid JPEGs available.

To compare deployments, run `docker stats --no-stream "$(docker compose ps -q app)"` after the initial scan and preview queue finish. Allow two minutes after closing the last tab. Compare several samples over a full health check interval. The **System** page reports the Ruby web process alone.

### Private data on the host

The service uses bind mounts under `./data` next to `compose.yaml`. Fresh installations use no named volumes. Inside Docker, each directory below belongs to UID and GID `10001:10001` with permissions `0700`. Host IDs can differ under rootless Docker or user namespace remapping. The offline preparation helper uses temporary permissions to set ownership and validate the directories. The regular service runs as UID 10001 with all Linux capabilities dropped and a read-only container filesystem.

| Host path | Container path | Contents and access |
| --- | --- | --- |
| `./data/state` | `/data/state` | Encrypted application state and lock |
| `./data/cams` | `/data/cams` | Per-camera JPEG previews |
| `./data/logs` | `/data/logs` | Optional [daily container logs](docs/logging.md) and gzip archives |
| `./data/config` | `/config` | Installation marker |
| `./data/keys` | `/keys` | Encryption key, read-only during normal operation |
| `./data/backups` | `/backups` | Encrypted backups, mounted only for offline maintenance |

Keep `./data` outside public web directories, Git and release archives. Private JPEGs are readable as ordinary files. Encrypt host storage, restrict access to Docker and keep the original file permissions. Camera recordings remain on the NAS.

### Backup and recovery

Stop the service before offline maintenance. In the project root, run the following commands to create and list verified backups and restart the service.

```sh
docker compose stop app
docker compose -f compose.yaml -f dockerbuild/compose.maintenance.yaml run --rm --no-deps app ruby bin/maintenance backup
docker compose -f compose.yaml -f dockerbuild/compose.maintenance.yaml run --rm --no-deps app ruby bin/maintenance list
docker compose start app
```

To restore an earlier backup to the same intact installation, replace `FILE.enc` with a filename from the list. Review the details before typing `YES` in the interactive terminal.

```sh
docker compose stop app
docker compose -f compose.yaml -f dockerbuild/compose.maintenance.yaml run --rm --no-deps app ruby bin/maintenance restore FILE.enc
docker compose start app
```

The maintenance tool verifies a fresh backup before replacing the current data. Backups include accounts, camera settings, IP rules and a limited audit log. A restore can reactivate old permissions and TOTP credentials. Review accounts, blocks, camera folders and deletions on an isolated network, rotate affected authentication factors and clear stale previews before reopening access.

For disaster recovery, also take a consistent snapshot of `./data` while the service is stopped. Preserve ownership and permissions, including hidden files. Keep protected copies of `.env`, the encryption key and installation marker separately. The app needs the matching key to read the data. Keep an independent backup off the Docker host. Back up NAS originals separately. A maintenance backup alone cannot restore an empty replacement host.

### Development and testing

```sh
docker compose config --quiet
docker compose -f compose.yaml -f dockerbuild/compose.maintenance.yaml config --quiet
docker build -f dockerbuild/Dockerfile --target test -t nvrviewer:test .
docker run --rm --tmpfs /tmp nvrviewer:test
```

With Python Playwright and Chromium installed, run `python3 app/test/login_browser.py` to check progress and error messages during setup, sign-in and two-factor verification. Run `python3 app/test/recordings_browser.py` to check infinite scroll, collapsible days, date labels and preview request counts. Both browser tests simulate transport responses offline.

The test image uses Minitest and synthetic FFmpeg recordings to check access control, recovery, file and network boundaries, WebSockets, timestamps and previews. See [Testing with network shares](docs/storage.md#testing-with-network-shares) for integration tests. This is a development build. The [App-Base review](docs/app-base.md) lists outstanding checks before production use.

## License

The application uses the [MIT license](LICENSE). The bundled [TweetNaCl.js 1.0.3](docs/TweetNaCl.LICENSE) comes from the `tweetnacl` npm package. Debian provides Ruby, Puma, Rack, FFmpeg, Samba, libnfs and the other runtime packages with their respective licenses under `/usr/share/doc`.
