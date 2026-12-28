# Universal NVR File Viewer

Browse and play recordings that network cameras save to a file server. This Ruby application reads SMB 2/3 and NFS 3 or 4.0 shares directly from Docker. **Access is read-only.** The native file reader needs no write permissions on the NAS, host mounts or privileged containers. Original recordings stay on the file server.

Search the archive by filename and filter by camera, date or file type. Play recordings in sequence, seek within supported files and optionally let viewers download originals. FFmpeg converts MKV files and other recordings in compatibility mode to H.264/AAC. A fresh installation has no users, sample cameras or default password.

## Quick start on the Docker host

Use Linux with Docker Engine and a current version of Docker Compose v2. These steps assume you open the browser **on the Docker host**. For access from another device on the LAN, follow the [HTTPS and HTTP/3 guide](docs/http3.md). Playback requires JavaScript, a secure browser context and service workers. Serve the app at the root of its own origin.

Run these commands from the project directory on a **fresh installation only**.

```sh
docker compose build app
docker compose run --rm maintenance ruby bin/maintenance init
docker compose up -d app
docker compose ps
```

1. Open `http://localhost:3000/setup`. The hostname must match the configured origin, which defaults to `localhost`.
2. Run `docker compose exec app appctl setup-token` in a private terminal. The single-use token expires after ten minutes. Keep it out of logs and messages.
3. Create an administrator account. Choose a time zone and a new password of 15 to 256 characters. Sign in at `/` and set up two-factor authentication under **My account**.
4. Open **Cameras → Add camera**. Enter the share and the camera folder separately. Select **Test connection and timestamp** to read a sample recording and check its date and time. The test leaves the configuration unchanged. Select **Save** to apply your settings.

Existing installations retain their configuration across restarts. The service stops if the data is missing or belongs to a different installation. Never reinitialize an existing installation. When migrating from the PHP application, configure camera folders and permissions again in the new interface. PHP sessions, password files and private previews are excluded from migration.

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
| `NVR_BIND` | `127.0.0.1` | Host address for the published port |
| `NVR_PORT` | `3000` | Local HTTP port |
| `NVR_ORIGIN` | `http://localhost:3000` | Exact browser origin. Update it when changing ports. The HTTP/3 override defaults to HTTPS. |
| `NVR_TRUSTED_PROXY` | Empty | Optional IP address of one direct proxy. Only this peer's overwritten `X-Real-IP` header is trusted. |
| `NVR_TEMP_BYTES` | `536870912` | Maximum bytes per temporary video copy for conversion and preview generation with seeking |
| `NVR_MAX_FILES` | `50000` | Maximum recordings indexed per camera, up to 64 cameras. Allow enough RAM for the index. |
| `NVR_THUMBNAIL_TIMEOUT` | `300` | Seconds per FFmpeg preview run, from 1 to 3600 |
| `NVR_DAILY_WRITE_MIB` | `1024` | Daily process write volume in MiB that triggers a warning on the System page |

Apply changes with `docker compose up -d`. Increase the Compose tmpfs allocation for larger temporary files. One conversion and one preview can run concurrently. Restrict the storage servers and camera network to trusted systems. Keep direct HTTP access on loopback. NaCl Box message encryption relies on trusted delivery of the scripts and public key.

### Backup and recovery

Application code lives in the read-only image. Docker maintains separate `data`, `config`, `keys` and `backups` volumes. HTTPS adds `caddy_data`. The web service has no access to the backups volume. Private JPEGs in the data volume are readable as ordinary files. Encrypt the volume and host storage, restrict file permissions and limit access to the Docker daemon. **Never use `docker compose down -v` on an installation you want to keep.**

```sh
docker compose stop app
docker compose run --rm maintenance ruby bin/maintenance backup
docker compose run --rm maintenance ruby bin/maintenance list
docker compose start app
```

To roll back the same intact installation, stop the app, run `docker compose run --rm maintenance ruby bin/maintenance restore FILE.enc` with the selected filename and confirm after checking the details. The maintenance service verifies a fresh backup before replacing the current data. Backups include accounts, camera settings, IP rules and a limited audit log. A restore can reactivate old permissions and TOTP credentials. Review accounts, blocks, camera folders and deletions on an isolated network, rotate affected authentication factors and clear stale previews before reopening access.

For disaster recovery, also take a consistent snapshot of the volumes while the services are stopped. Keep protected copies of the keys and installation marker separately. The app needs the matching key to read the data. Back up NAS originals separately. The maintenance backup alone cannot restore an empty replacement host.

### Development and testing

```sh
docker compose config --quiet
docker build --target test -t nvrviewer:test .
docker run --rm --tmpfs /tmp nvrviewer:test
```

The test image uses Minitest and synthetic FFmpeg recordings to check access control, recovery, file and network boundaries, WebSockets, timestamps and previews. See [Testing with network shares](docs/storage.md#testing-with-network-shares) for integration tests. This is a development build. The [App-Base review](docs/app-base.md) lists outstanding checks before production use.

## License

The application uses the [MIT license](LICENSE). The bundled [TweetNaCl.js 1.0.3](docs/TweetNaCl.LICENSE) comes from the `tweetnacl` npm package. Debian provides Ruby, FFmpeg, Samba, libnfs and the other runtime packages with their respective licenses under `/usr/share/doc`.
