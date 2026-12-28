# App-Base v22 review and test results

This review covers all 91 Markdown notes in the supplied collection. The start page and indexes serve as navigation aids. The app retains the PHP viewer's dark visual design and archive workflow. The sample programs, screenshots, and reports in the collection are reference material. Historical test results refer to earlier Ruby builds. The checks below describe how to validate the current deployment.

- [01 Engineering principles, 02 Engineering practices, and release criteria P01 through P15](principles-review.md)
- [05 Authentication and 06 Privacy and data protection](security-review.md)
- Chapters 03, 04, and 07 appear below.

**This build is intended for testing.** Production deployment requires testing on the target NAS and client devices, an independent security review, backup and recovery exercises, agreed privacy procedures, and a verified release package. Pay particular attention to network boundaries around the file shares and access to the unencrypted JPEG thumbnails in `./data/cams` on the Docker host.

## 03 Operations

| Topic | Implementation and limitations |
| --- | --- |
| Dependency updates | The image uses Debian 13 packages and includes a local copy of TweetNaCl.js. Replace the image as a unit. The running service has no automatic package manager. Rebuild regularly and review version changes and security advisories. |
| Checking administrator access after changes | The admin panel prevents administrators from blocking their own IP address or deleting, demoting, or disabling their own account. The separate 120-second connectivity check and independent rollback process remain unimplemented. |
| Backup and full recovery | The offline tool verifies that it can decrypt the backup and creates a separate backup before restoring. It checks the installation and requires exclusive access. There is no full cross-system import or automatic reconciliation of later deletions and blocks. See the [README](../README.md). |
| Readiness and shutdown | After initialization, the loopback-only `/ready` endpoint checks worker health. Compose runs a health check. The service handles SIGINT and SIGTERM. A slow NAS leaves the start page available and the affected camera can report an error. There is no watchdog for external NAS failures. |
| Exclusive access and installation state | The service uses an exclusive file lock, explicit initialization, encrypted state, and a separate installation marker. A failure during initial activation may require maintenance. |
| Safe code loading | The service has no script console, code upload, or dynamic code loader. Deploy updates through the container image. |
| Data viewer and editor | The **System** page offers a searchable, read-only view of permitted camera and account metadata. Passwords, verifiers, TOTP secrets, and session credentials remain hidden. Editing opens the appropriate form. There is no SQL editor or unrestricted filesystem access. |
| Docker and platforms | Linux Compose runs the service under a restricted UID with Linux capabilities dropped, a read-only container filesystem, and tmpfs. The runtime has been tested on x86-64. ARM, Synology Container Manager, and other platforms still need validation. |
| Docker directories and backup protection | The image includes code from `app/` under `/app`. [Compose](../compose.yaml) mounts individual directories from `./data` at `/data/state`, `/data/cams`, `/data/logs`, `/config` and `/keys`. The web service mounts `/keys` read-only. Only [offline maintenance](../dockerbuild/compose.maintenance.yaml) mounts `./data/backups` at `/backups`. |
| External connections | Short-lived processes read directly from the file server with connection and read timeouts. The connection test reads one byte from a sample file, checks the filename pattern, and shows the recording time in the account's time zone. See [storage access](storage.md). |
| IP blocklists | The viewer supports local IP and CIDR rules and automatic sign-in blocks. It does not download external blocklists. A block can affect multiple devices behind NAT. |
| Platform-specific installation packages | The [Dockerfile](../dockerbuild/Dockerfile) uses the project root as the build context and provides test and runtime targets. The default Compose service runs the Ruby app directly on Puma. An offline override runs maintenance commands from the same image. The ZIP archive contains source code for a local build. No signed binary package is available. |
| Logging and forwarding | A bounded, encrypted audit log records account, camera, and access events. The [container logger](logging.md) sends warnings, errors and critical events to stderr and supports optional daily files, gzip compression and configurable retention. Comprehensive HTTP access logs with correlation IDs, external tamper protection, and log forwarding are unavailable. |
| Local emergency access | The local maintenance tool requires exclusive access and confirmation and creates a backup. Unauthenticated users cannot reset an account over HTTP. See the [recovery guide](auth.md). |
| VictoriaMetrics history | The System page shows current process metrics. It does not retain historical time series. |
| Emergency updates | Apply security updates by switching to an externally verified image. There is no live patch service. |
| Online status and sessions | Each [browser tab has a WebSocket connection](live.md) with ping and pong messages, session revocation, reconnection, and time-limited editor confirmations. |
| OpenWrt with APK and LuCI | Outside the target platform. |
| Optional hostname binding | The viewer accepts multiple hostnames without a list. A proxy can restrict the published names. Write requests and WebSockets must come from the origin of the current request. |
| Prometheus and VictoriaLogs | The System page shows selected operational data. External export is unavailable. |
| Process isolation and extensions | One container runs Ruby with Puma, the storage reader and FFmpeg with separate [Landlock profiles](landlock.md) under a shared UID. The app has no extension interface. |
| REST API and token rotation | The encrypted browser interface is internal. It provides neither a public automation API nor long-lived API tokens. |
| Release signing | No release has been published and no production signing keys were used. An independent comparison build and signature verification remain outstanding. |
| Single-file Ruby distribution | The image contains multiple Ruby modules and a native helper. Single-file distribution does not apply. |
| Signed configuration changes | The service validates settings and uses revisions, locks, and authenticated encryption for stored state. A separate signing service and immutable revision log are still missing. |
| Safe string handling | The app uses text nodes, HTML escaping for dynamic content, fixed lists of allowed actions, JSON, and separate process arguments. Filenames never pass through a shell. |
| Update acceptance | A separate test build and documented checks are available. The project lacks a fully automated release and rollback process. |
| Update screen and restarts | The System page shows runtime information. Operators restart and update containers outside the browser. The service has no access to the Docker socket. |
| WebSockets and control messages | The service limits connection counts and exchanges versioned binary control events. Remote device control is unavailable. Application messages use an encrypted channel. Native playback and downloads use a restricted stream URL obtained through this channel. |
| Web server and reverse proxy | Puma serves HTTP/1.1 and WebSocket upgrades directly on TCP port 3000 by default. Operators may specify trusted proxy addresses and networks. See [HTTP and reverse proxies](http.md). |
| Scheduling and watchdogs | Event-driven threads use monotonic deadlines. Compose restarts the service after process exit according to its restart policy. There is no independent job watchdog or scheduling interface. |
| Certificate import and revocation | The viewer has no server certificate or private TLS key. Manage certificates and revocation at an external HTTPS proxy if used. |
| Certificates and ACME | Certificate issuance and renewal are outside the application. |

## 04 Code and templates

The viewer applies the relevant examples for record creation and uploads, permissions and pagination, write buffering, edit locks, and change detection. It does not support uploads. A single writer persists security-sensitive changes immediately. The queue and file index stay in memory.

`app/test/viewer_test.rb` covers timestamps, camera name uniqueness, permissions, thumbnails, backups, and message binding. The authentication, WebSocket, storage, and thumbnail tests cover the other modules. The collection's template code and test status reports describe the reference implementations only.

## 07 User interface

| Topic | Implementation and limitations |
| --- | --- |
| Notifications and alerts | Local notices report connection issues, scan errors, and thumbnail failures. The System page warns about write volume. There are no external notification channels. |
| File and folder selection | Users enter a relative camera folder. The server validates the path and offers a read-only connection test. There is no general file browser. |
| Desktop and mobile | Both layouts support the same actions. The app uses a sidebar or menu button, a responsive gallery, native dialogs, and video controls. Chromium tests covered desktop and mobile widths. Other touch devices and screen readers still need testing. |
| Browser caching | Sensitive responses and scripts use `no-store`. A service worker can handle virtual playback URLs in a secure browser context. Direct LAN playback uses a session-bound HTTP stream. The player never creates a full video file or a persistent media cache. |
| HTML first | The page structure, navigation, inputs, filters, and video player use HTML. Local JavaScript protects forms, decrypts lists and images, manages sessions, and updates status. The app requires JavaScript to send credentials and display the complete archive. |
| Hover and focus | Visible focus indicators, labeled buttons, Escape, and keyboard navigation support interaction. Hovering alone never triggers an action. |
| Navigation and design | The interface retains the original viewer's colors, contrast, typography, and video cards. Sidebar items depend on permissions. The interface uses English and has no separate translation module. |
| Grid and spacing | CSS Grid supports selectable column counts and responsive form rows. |
| SVG and full-page screenshots | The interface uses local SVG icons. Full desktop and mobile screenshots use synthetic recordings. |
| Tables and live views | The archive supports filters, loads 24 results at a time on scroll and groups them by date, newest first. Column sorting is unavailable in some administrative lists. |
| Tabler controls | The original visual design takes priority. The app uses native form controls, cards, checkboxes, and confirmation dialogs without external CDN dependencies. |

## HTTP deployment checks

- Chromium connected directly to Puma over HTTP/1.1 at a test hostname with no secure browser context. Setup, sign-in, WebSocket messages, preview loading, playback in both modes and byte-for-byte original downloads worked with 60 synthetic recordings. Signing out invalidated the stream URL. A 10.5-second idle interval generated no extra HTTP requests.
- A separate test proxy terminated HTTPS and forwarded HTTP/1.1 to Puma. Chromium received WebSocket frames over WSS, used a secure session cookie and cleared it on logout.
- The internal health probe succeeded on a custom port. An external request to `/ready` returned 404 even with a forwarded loopback address. Puma returned 413 for a 65,537-byte request. The service shut down cleanly with a live WebSocket open.
- An isolated Debian VM with Landlock ABI 6 ran Puma as UID 10001 in `required` mode. The health probe and setup page worked. Profile tests confirmed filesystem boundaries and the denial of TCP connections and listeners for FFmpeg. Check the [active ABI](landlock.md) on the deployment host.

## Earlier archive and streaming checks

- The offline Chromium tests in `app/test/recordings_browser.py` exercise date grouping across batches, account time zones and the spring daylight saving transition. With 24 completed thumbnails, five simulated preview updates issued no additional requests. In the previous build, the same updates issued five list and 120 thumbnail requests through the encrypted channel.
- A separate Chromium test used 60 synthetic recordings in a read-only test folder. With service workers blocked and enabled, the browser played original and converted video, downloaded the exact original bytes, displayed four day groups over three batches and applied date filters. A native byte-range read returned exactly the requested 100 bytes. The old URL failed after sign-out.
- An isolated, read-only Ganesha export supplied a synthetic MP4 over NFSv3 and NFSv4. Both versions returned the original bytes for playback and download. FFmpeg produced a decodable compatibility stream and a 640 × 360 JPEG from the same source. Test the actual NAS policies and camera codecs on the deployment network.

## Single-container deployment checks

Follow the [installation and upgrade instructions](../README.md) using synthetic data on an isolated network before connecting real cameras.

- Verify that Compose publishes one TCP port on the configured host address. The offline maintenance override removes published ports and the thumbnail and log mounts, grants write access to the key directory, mounts the backup directory and disables networking.
- Confirm the [HTTP health check](http.md#verification) passes and that setup works from a private address. After finishing setup, verify that `/setup` is unavailable and that ordinary sign-in still works.
- Confirm that repeating the installer cannot replace an existing store. If migrating from named volumes, check ownership, backup recovery and preservation of the original volumes and data.
- If using an external proxy, verify that **Sessions** shows the expected client addresses, [WebSockets](live.md) stay connected and playback, range requests and downloads work through the proxy.

## Earlier deployment test results

- A Docker build from sources with execute bits removed restored the command-line scripts to mode `0755`. Invoking the setup tool through Ruby also worked on a script without execute permission. Chromium completed first setup, user creation, a password change and sign-in using ten-character passwords. Offline password recovery rejected nine characters and accepted ten.
- Client IP tests covered multiple IPv4 and IPv6 proxy networks, spoofed headers, malformed chains and both setup requests. A valid setup token rejected from a public address remained usable from a private address.
- A separate integration test used Samba and NFS-Ganesha on an isolated Docker network. For each of SMB, NFSv3, and NFSv4, the viewer read one synthetic MP4 and one synthetic MKV. Running as UID 10001, it generated six 640 × 360 JPEGs with permissions `0600`. After a restart, the paths and modification times were unchanged. The setup page then returned HTTP 404.
- A Chromium test covered setup, sign-in, connection testing, saving all three cameras, MP4 playback, MKV conversion, administrative pages, edit locking, and sign-out. A request for bytes 100 through 199 returned HTTP 206 and exactly 100 bytes. Changing the saved SMB camera's time zone to UTC while keeping the same destination did not require re-entering the SMB password.
- A viewer account saw two recordings from its one assigned camera. The service denied a request for another camera's thumbnail, a download of the original without permission, and an attempt to delete the camera.
- For `20261005/063601.mkv`, an account set to `Europe/Vienna` saw 06:36:01 when the camera also used Vienna time and 08:36:01 when the camera used UTC. Automated tests also cover midnight, the missing spring hour, and the repeated autumn hour during daylight saving time transitions.
- The rootless test network’s gateway presented a shared client IP. Verify how client addresses are forwarded on the target system.

All test accounts, recordings, and cached content were synthetic. The restart check verified immediate availability. A long-running test spanning many scheduled 30-minute cycles remains outstanding.
