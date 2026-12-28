# Universal NVR File Viewer

Browse and play recordings that network cameras save to a file server. This Ruby application reads SMB 2/3 and NFS 3 or 4.0 shares directly from Docker. **Access is read-only.** The native file reader needs no write permissions on the NAS, host mounts or privileged containers. Original recordings stay on the file server.

Search the archive by filename and filter by camera, date or file type. Play recordings in sequence, seek within supported files and optionally let viewers download originals. FFmpeg converts MKV files and other recordings in compatibility mode to H.264/AAC. A fresh installation has no users, sample cameras or default password.

## Quick start on the LAN

Follow these steps for a **new Linux installation**. If you already have accounts or camera settings, go to [Upgrade an existing installation](#upgrade-an-existing-installation).

One container includes Ruby, Caddy, FFmpeg and the read-only storage reader. The default setup page is **[https://10.0.0.10:3000/setup](https://10.0.0.10:3000/setup)**. You can change the address before starting the service.

### 1. Check the Docker host

Use a Linux host with a stable private IP address, Docker Engine and Docker Compose **v2.24.4 or newer**. Install [Docker Engine and the Compose plugin](https://docs.docker.com/engine/install/) for your distribution if necessary. You also need OpenSSL to check the certificate and a browser with JavaScript and service workers enabled.

Run these commands on the Docker host using an account authorized to manage Docker.

```sh
docker version
docker compose version
ip -brief address
```

Check that Docker reports a running server. Identify the LAN address that other devices can reach. The host needs Internet access for the image build and network access to the NAS for playback. Prepare a dedicated read-only NAS account or export restricted to the camera folders.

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

For a release ZIP, use the actual filename and extracted directory. Run the remaining host commands from the directory containing `Dockerfile`, `compose.yaml`, `compose.maintenance.yaml` and [`.env.example`](.env.example).

### 3. Configure the LAN address

Create `.env` from the example if it does not already exist. Open it in your preferred text editor.

```sh
cp -n .env.example .env
```

For direct browser access at `https://10.0.0.10:3000/setup`, use these settings.

```dotenv
NVR_BIND=10.0.0.10
NVR_PORT=3000
NVR_TRUSTED_PROXIES=
NVR_LANDLOCK=required
```

- **Address and port.** Set `NVR_BIND` to an address from step 1. Compose derives the HTTPS origin from the address and port. For example, `NVR_BIND=192.168.10.20` gives you `https://192.168.10.20:3000/setup`. Substitute your address in all examples below. For a DNS name, set `NVR_ORIGIN` to the exact HTTPS origin, including the port and excluding `/setup`. Port 3100 is reserved for Ruby.
- **Firewall.** Allow the selected port from the intended LAN over TCP for HTTPS and UDP for HTTP/3. Clients can fall back to HTTP/2 or HTTP/1.1 over TCP. Keep the service private.
- **Direct clients.** Leave `NVR_TRUSTED_PROXIES=` empty. The bundled Caddy service requires no entry. Adding your PC or LAN here makes the app expect forwarding headers from ordinary browsers.
- **Optional external proxy.** List only dedicated proxy addresses or CIDRs, for example `NVR_TRUSTED_PROXIES=10.0.1.5,10.0.2.0/28`. Check [trusted proxy requirements](docs/http3.md#trusted-reverse-proxies) before enabling this.

### 4. Validate the configuration, build and check Landlock

```sh
docker compose config --quiet
docker compose -f compose.yaml -f compose.maintenance.yaml config --quiet
docker compose build app
docker compose run --rm --no-deps app /app/bin/landlock --abi
```

The first two commands should finish without errors. The last command prints the Landlock ABI available inside the container.

| Result | Next step |
| --- | --- |
| 3 or higher | Keep `NVR_LANDLOCK=required`. Continue to startup to verify that the kernel accepts the profiles. |
| 0, 1 or 2 | The default service refuses to start. Choose a host kernel and runtime with ABI 3 or newer. |
| Error or exit code 125 | Check the host security policy and runtime logs. Resolve the cause before continuing. |

For an isolated compatibility test on an unsupported kernel, you can explicitly set `NVR_LANDLOCK=auto`. **This permits startup without Landlock process isolation on ABI 0–2.** On supported kernels, `auto` still enforces the profiles. A failed rule installation stops startup in either mode. See [host requirements and compatibility mode](docs/landlock.md#check-the-deployment-host).

### 5. Initialize once and start the service

**Run initialization only on a fresh installation with empty volumes.** The maintenance override starts a temporary container without network access. It creates the installation marker, encryption key and initial state.

```sh
docker compose -f compose.yaml -f compose.maintenance.yaml run --rm app ruby bin/maintenance init
```

Wait for `Installation initialized.` before starting the regular service. This step creates the encryption key for stored data. You will request a separate, temporary setup token in step 7.

```sh
docker compose up -d --wait app
docker compose ps
docker compose exec -T app ruby /app/bin/healthcheck
```

The app should report `healthy`. The last command checks the Ruby backend and makes a certificate-verified HTTPS request through Caddy. It exits silently on success. If startup fails, inspect `docker compose logs --tail=100 app` and [troubleshoot the installation](#troubleshooting). Keep the existing volumes intact.

### 6. Verify and trust the local certificate

Caddy creates a local certificate authority (CA). Export **only its public root certificate** on the Docker host. Choose a new output filename if the one below already exists.

```sh
docker compose exec -T app cat /tls/caddy/pki/authorities/local/root.crt > "$HOME/nvr-root.crt"
openssl x509 -in "$HOME/nvr-root.crt" -noout -fingerprint -sha256
```

1. Transfer `nvr-root.crt` over a trusted channel to each device that will use the viewer. Keep the private keys in the protected `tls` volume.
2. On each device, compare the certificate’s SHA-256 fingerprint with the value shown on the Docker host. Import the verified certificate into the browser or operating system’s trusted root store. Limit trust to the intended devices because this CA can issue certificates for other names.
3. Open **[the setup page](https://10.0.0.10:3000/setup)** from your private network. Confirm that the address is correct and the browser shows no certificate warnings. See [Trust the local CA](docs/http3.md#trust-the-local-ca) for more detail.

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

Enter the token in **Setup token**, choose a username and an IANA time zone such as `Europe/Vienna`, then enter a new password of **10 to 256 characters** twice. Use a unique password. Predictable passwords and simple repeated patterns are rejected. Complete setup, return to [the sign-in page](https://10.0.0.10:3000/) and sign in. Set up two-factor authentication under **My account** and store the recovery codes securely. Check the active Landlock ABI under **System**.

### 8. Connect and test a camera

1. Open **Cameras → Add camera**. Choose SMB or NFS and give the camera a unique name.
2. Enter the server, share or export, and relative folder separately. For example, use SMB server `nas.lan`, share `Cameras` and folder `Garden/North`. Supply the read-only credentials. For NFS, see [Storage access](docs/storage.md).
3. For a recording such as `Garden/North/20261005/063606.mp4`, enter `%Y%m%d/%H%M%S` as the pattern and `mp4` as the extension. Select the camera’s clock and time zone.
4. Select **Test connection and timestamp**. Verify that the sample file and time are correct, then select **Save**. The test itself leaves the settings unchanged.
5. Open the archive, wait for the first scan, and play a recording. Confirm the date, thumbnail and playback. Repeat for each camera. Use [Cameras and time zones](#cameras-and-time-zones) for other filename layouts.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Cannot bind the address or port | Confirm `NVR_BIND` appears in `ip -brief address`. Check for a port conflict and allow the selected TCP and UDP port on the LAN. |
| Both `/` and `/setup` return 403 | For direct access, clear `NVR_TRUSTED_PROXIES`, remove legacy `NVR_TRUSTED_PROXY` and check shell overrides. Run `docker compose up -d --force-recreate --wait app` to apply the change. See [Fix a 403 on both pages](docs/http3.md#fix-a-403-on-both-pages). |
| Certificate warning | Check the exact hostname or IP, port, device clock and verified CA fingerprint. Resolve warnings before entering credentials. |
| Token unavailable, invalid or expired | Check `docker compose ps`. Use the running app container and request a fresh token. Only the newest token works. After setup, use `/` to sign in or follow [local recovery](docs/auth.md). |
| Permission denied when requesting a token | Use the explicit Ruby command in step 7. Check access to the Docker daemon on the host and use the app’s configured user in the container. |
| Missing state or key | Check the Compose project name and the original `data`, `config` and `keys` volumes. The app stops if they are missing or mismatched. Never reinitialize an existing installation. |
| No recordings or incorrect times | Check NAS permissions, protocol version, folder, extension list, filename pattern and time zone. Repeat **Test connection and timestamp**. |

## Upgrade an existing installation

1. Record your current version, project name and `.env` settings. Keep the same Docker host, Compose project name and named volumes. For a previous two-container installation, first follow [HTTPS, proxy networks and migration](docs/http3.md#migrating-from-the-two-container-deployment).
2. Stop the old service with its existing Compose files. Take a [verified backup and a consistent volume snapshot](#backup-and-recovery) with the old version. When following the backup example, skip its final `docker compose start app` command so the service stays stopped during the upgrade. Preserve `data`, `config`, `keys`, `tls` and `backups`. **Never run `docker compose down -v` or the initialization command during an upgrade.**
3. For Git, review `git status`, preserve local changes and run `git pull --ff-only` on your deployment branch. For a ZIP, extract into a new directory and bring over the existing `.env`. Compare it with the new `.env.example`. Preserve any custom Compose project name or `-p` option.
4. In the updated project directory, repeat step 4 to validate, build and check Landlock. Start the new image with the existing volumes.

   ```sh
   docker compose up -d --wait app
   docker compose ps
   docker compose exec -T app ruby /app/bin/healthcheck
   ```

5. If the CA changed, verify and trust the new root. Sign in with an existing account and verify camera access, playback, permissions and the active Landlock ABI. If the upgrade fails, keep access restricted while you restore the previous image and matching volume snapshot.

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

- Scans run at startup, after camera changes, when you open or refresh the archive, and every 30 minutes. The viewer combines repeat scans within 30 seconds. A single background worker prioritizes missing previews for visible recordings.
- The app saves private JPEGs in `/data/cams/<camera-name>/previews/<recording-id>.jpg`. The longer edge is at most 640 pixels, typically 640 × 360 for 16:9 video. Smaller recordings keep their original resolution. A change to file size, modification time or camera configuration revision triggers a new preview. Completed scans remove stale previews.
- FFmpeg samples every 500 ms until it finds a decodable frame that is not black. If every sampled frame is black or unreadable, the cache stays empty and the next scan retries. See [Frame checks and limits](docs/thumbnail.md).
- MP4 recordings with browser-supported codecs support seeking via byte ranges. For other codecs, choose **Compatibility mode**. Conversion is limited to one stream at a time and one hour per stream, with no seeking. The server allows four concurrent media transfers in total. Download permissions control export of originals. Viewers who can play a recording can still capture it.

## Administration and deployment

[Accounts, TOTP, IP rules and recovery](docs/auth.md) · [WebSockets and edit locks](docs/live.md) · [HTTPS and HTTP/3](docs/http3.md) · [App-Base v22 review](docs/app-base.md)

| Variable in `.env` | Default | Purpose |
| --- | --- | --- |
| `NVR_BIND` | `10.0.0.10` | Private host address for TCP and UDP |
| `NVR_PORT` | `3000` | HTTPS port on the host and in the container |
| `NVR_ORIGIN` | `https://10.0.0.10:3000` | Exact HTTPS origin, derived from the bind address and port unless explicitly set |
| `NVR_TRUSTED_PROXIES` | Empty | Comma-separated [trusted proxy IPs or CIDRs](docs/http3.md#trusted-reverse-proxies), e.g. `10.0.1.5,10.0.2.0/28,fd42:20::/64` |
| `NVR_LANDLOCK` | `required` | Require Landlock enforcement. Explicit `auto` permits operation without Landlock on unsupported kernels. |
| `NVR_TEMP_BYTES` | `536870912` | Maximum bytes per temporary video copy for conversion and preview generation with seeking |
| `NVR_MAX_FILES` | `50000` | Maximum recordings indexed per camera, up to 64 cameras. Allow enough RAM for the index. |
| `NVR_THUMBNAIL_TIMEOUT` | `300` | Seconds per FFmpeg preview run, from 1 to 3600 |
| `NVR_DAILY_WRITE_MIB` | `1024` | Daily process write volume in MiB that triggers a warning on the System page |

Apply changes with `docker compose up -d`. Increase the Compose tmpfs allocation for larger temporary files. One conversion and one preview can run concurrently. Restrict the storage servers and camera network to trusted systems. The internal Ruby listener stays on container loopback. NaCl Box message encryption relies on trusted delivery of the scripts and public key.

### Backup and recovery

Application code lives in the read-only image. Docker maintains separate `data`, `config`, `keys`, `tls` and `backups` volumes. The `tls` volume contains private CA keys. The web service has no access to the backups volume. Private JPEGs in the data volume are readable as ordinary files. Encrypt the volume and host storage, restrict file permissions and limit access to the Docker daemon. **Never use `docker compose down -v` on an installation you want to keep.**

```sh
docker compose stop app
docker compose -f compose.yaml -f compose.maintenance.yaml run --rm app ruby bin/maintenance backup
docker compose -f compose.yaml -f compose.maintenance.yaml run --rm app ruby bin/maintenance list
docker compose start app
```

To roll back the same intact installation, stop the app, run `docker compose -f compose.yaml -f compose.maintenance.yaml run --rm app ruby bin/maintenance restore FILE.enc` with the selected filename and confirm after checking the details. The maintenance service verifies a fresh backup before replacing the current data. Backups include accounts, camera settings, IP rules and a limited audit log. A restore can reactivate old permissions and TOTP credentials. Review accounts, blocks, camera folders and deletions on an isolated network, rotate affected authentication factors and clear stale previews before reopening access.

For disaster recovery, also take a consistent snapshot of the volumes while the services are stopped. Keep protected copies of the keys and installation marker separately. The app needs the matching key to read the data. Back up NAS originals separately. The maintenance backup alone cannot restore an empty replacement host.

### Development and testing

```sh
docker compose config --quiet
docker compose -f compose.yaml -f compose.maintenance.yaml config --quiet
docker build --target test -t nvrviewer:test .
docker run --rm --tmpfs /tmp nvrviewer:test
```

The test image uses Minitest and synthetic FFmpeg recordings to check access control, recovery, file and network boundaries, WebSockets, timestamps and previews. See [Testing with network shares](docs/storage.md#testing-with-network-shares) for integration tests. This is a development build. The [App-Base review](docs/app-base.md) lists outstanding checks before production use.

## License

The application uses the [MIT license](LICENSE). The bundled [TweetNaCl.js 1.0.3](docs/TweetNaCl.LICENSE) comes from the `tweetnacl` npm package. The image includes Caddy from the official Caddy image. Debian provides Ruby, FFmpeg, Samba, libnfs and the other runtime packages with their respective licenses under `/usr/share/doc`.
