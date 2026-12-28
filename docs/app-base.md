# App-Base v22 review and test results

This review covers all 91 Markdown notes in the supplied collection. The start page and indexes serve as navigation aids. The app retains the PHP viewer's dark visual design and archive workflow. The sample programs, screenshots, and reports in the collection are reference material. The tests below ran separately against the Ruby viewer.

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
| Readiness and shutdown | After initialization, the internal `/ready` endpoint checks worker health. Compose runs a health check. The service handles SIGINT and SIGTERM. A slow NAS leaves the start page available and the affected camera can report an error. There is no watchdog for external NAS failures. |
| Exclusive access and installation state | The service uses an exclusive file lock, explicit initialization, encrypted state, and a separate installation marker. A failure during initial activation may require maintenance. |
| Safe code loading | The service has no script console, code upload, or dynamic code loader. Deploy updates through the container image. |
| Data viewer and editor | The **System** page offers a searchable, read-only view of permitted camera and account metadata. Passwords, verifiers, TOTP secrets, and session credentials remain hidden. Editing opens the appropriate form. There is no SQL editor or unrestricted filesystem access. |
| Docker and platforms | Linux Compose runs the service under a restricted UID with Linux capabilities dropped, a read-only container filesystem, and tmpfs. The runtime has been tested on x86-64. ARM, Synology Container Manager, and other platforms still need validation. |
| Docker directories and backup protection | The image includes code from `app/` under `/app`. [Compose](../compose.yaml) mounts individual directories from `./data` at `/data/state`, `/data/cams`, `/data/logs`, `/config`, `/keys` and `/tls`. The web service mounts `/keys` read-only. Only [offline maintenance](../dockerbuild/compose.maintenance.yaml) mounts `./data/backups` at `/backups`. |
| External connections | Short-lived processes read directly from the file server with connection and read timeouts. The connection test reads one byte from a sample file, checks the filename pattern, and shows the recording time in the account's time zone. See [storage access](storage.md). |
| IP blocklists | The viewer supports local IP and CIDR rules and automatic sign-in blocks. It does not download external blocklists. A block can affect multiple devices behind NAT. |
| Platform-specific installation packages | The [Dockerfile](../dockerbuild/Dockerfile) uses the project root as the build context and provides test and runtime targets. The default Compose service includes Caddy and HTTPS. An offline override runs maintenance commands from the same image. The ZIP archive contains source code for a local build. No signed binary package is available. |
| Logging and forwarding | A bounded, encrypted audit log records account, camera, and access events. The [container logger](logging.md) sends warnings, errors and critical events to stderr and supports optional daily files, gzip compression and configurable retention. Comprehensive HTTP access logs with correlation IDs, external tamper protection, and log forwarding are unavailable. |
| Local emergency access | The local maintenance tool requires exclusive access and confirmation and creates a backup. Unauthenticated users cannot reset an account over HTTP. See the [recovery guide](auth.md). |
| VictoriaMetrics history | The System page shows current process metrics. It does not retain historical time series. |
| Emergency updates | Apply security updates by switching to an externally verified image. There is no live patch service. |
| Online status and sessions | Each [browser tab has a WebSocket connection](live.md) with ping and pong messages, session revocation, reconnection, and time-limited editor confirmations. |
| OpenWrt with APK and LuCI | Outside the target platform. |
| Optional hostname binding | The viewer accepts multiple hostnames without a list. A proxy can restrict the published names. Write requests and WebSockets must come from the HTTPS origin of the current request. |
| Prometheus and VictoriaLogs | The System page shows selected operational data. External export is unavailable. |
| Process isolation and extensions | One container runs Ruby, Caddy, the storage reader and FFmpeg with separate [Landlock profiles](landlock.md) under a shared UID. The app has no extension interface. |
| REST API and token rotation | The encrypted browser interface is internal. It provides neither a public automation API nor long-lived API tokens. |
| Release signing | No release has been published and no production signing keys were used. An independent comparison build and signature verification remain outstanding. |
| Single-file Ruby distribution | The image contains multiple Ruby modules and a native helper. Single-file distribution does not apply. |
| Signed configuration changes | The service validates settings and uses revisions, locks, and authenticated encryption for stored state. A separate signing service and immutable revision log are still missing. |
| Safe string handling | The app uses text nodes, HTML escaping for dynamic content, fixed lists of allowed actions, JSON, and separate process arguments. Filenames never pass through a shell. |
| Update acceptance | A separate test build and documented checks are available. The project lacks a fully automated release and rollback process. |
| Update screen and restarts | The System page shows runtime information. Operators restart and update containers outside the browser. The service has no access to the Docker socket. |
| WebSockets and control messages | The service limits connection counts and exchanges versioned binary control events. Remote device control is unavailable. Application messages use an encrypted channel. The native HTTPS player and downloads exchange a channel request for a restricted stream URL. |
| Web server and reverse proxy | Caddy terminates HTTPS on TCP and UDP port 3000 and forwards approved routes to WEBrick on loopback. HTTP/3, HTTP/2, HTTP/1.1, WebSockets, request limits and multiple trusted proxy networks are supported. See [HTTPS and HTTP/3](http3.md). |
| Scheduling and watchdogs | Event-driven threads use monotonic deadlines. Compose restarts the service after process exit according to its restart policy. There is no independent job watchdog or scheduling interface. |
| Certificate import and revocation | TLS terminates at the proxy. The Ruby app holds no TLS key and has no certificate management interface. |
| Certificates and ACME | Caddy uses a private certificate authority for LAN deployments. Clients must trust the verified root CA. No automated public ACME deployment has been validated. |

## 04 Code and templates

The viewer applies the relevant examples for record creation and uploads, permissions and pagination, write buffering, edit locks, and change detection. It does not support uploads. A single writer persists security-sensitive changes immediately. The queue and file index stay in memory.

`app/test/viewer_test.rb` covers timestamps, camera name uniqueness, permissions, thumbnails, backups, and message binding. The authentication, WebSocket, storage, and thumbnail tests cover the other modules. The collection's template code and test status reports describe the reference implementations only.

## 07 User interface

| Topic | Implementation and limitations |
| --- | --- |
| Notifications and alerts | Local notices report connection issues, scan errors, and thumbnail failures. The System page warns about write volume. There are no external notification channels. |
| File and folder selection | Users enter a relative camera folder. The server validates the path and offers a read-only connection test. There is no general file browser. |
| Desktop and mobile | Both layouts support the same actions. The app uses a sidebar or menu button, a responsive gallery, native dialogs, and video controls. Chromium tests covered desktop and mobile widths. Other touch devices and screen readers still need testing. |
| Browser caching | Sensitive responses and scripts use `no-store`. The service worker handles virtual playback URLs. Browsers without a controlling worker use a session-bound HTTPS stream. The player never creates a full video file or a persistent media cache. |
| HTML first | The page structure, navigation, inputs, filters, and video player use HTML. Local JavaScript protects forms, decrypts lists and images, manages sessions, and updates status. The app requires JavaScript to send credentials and display the complete archive. |
| Hover and focus | Visible focus indicators, labeled buttons, Escape, and keyboard navigation support interaction. Hovering alone never triggers an action. |
| Navigation and design | The interface retains the original viewer's colors, contrast, typography, and video cards. Sidebar items depend on permissions. The interface uses English and has no separate translation module. |
| Grid and spacing | CSS Grid supports selectable column counts and responsive form rows. |
| SVG and full-page screenshots | The interface uses local SVG icons. Full desktop and mobile screenshots use synthetic recordings. |
| Tables and live views | The archive supports filters, loads 24 results at a time on scroll and groups them by date, newest first. Column sorting is unavailable in some administrative lists. |
| Tabler controls | The original visual design takes priority. The app uses native form controls, cards, checkboxes, and confirmation dialogs without external CDN dependencies. |

## Archive and streaming checks

- The offline Chromium tests in `app/test/recordings_browser.py` exercise date grouping across batches, account time zones and the spring daylight saving transition. With 24 completed thumbnails, five simulated preview updates issued no additional requests. In the previous build, the same updates issued five list and 120 thumbnail requests through the encrypted channel.
- A separate Chromium test used the Docker HTTPS service and 60 synthetic recordings in a read-only test folder. With service workers blocked and enabled, the browser played original and converted video, downloaded the exact original bytes, displayed four day groups over three batches and applied date filters. A native byte-range read returned exactly the requested 100 bytes. The old URL failed after sign-out.
- An isolated, read-only Ganesha export supplied a synthetic MP4 over NFSv3 and NFSv4. Both versions returned the original bytes for playback and download. FFmpeg produced a decodable compatibility stream and a 640 × 360 JPEG from the same source. Test the actual NAS policies and camera codecs on the deployment network.
- The Docker host for these checks lacks Landlock. The two kernel enforcement tests were skipped. The earlier enforcing guest results below apply to the previously tested build.

## Single-container checks

The results below describe the tested builds. Recheck bind mounts, ownership and recovery on the deployment host after moving from Docker volumes to `./data`.

- The default Compose configuration defines one service with TCP and UDP port 3000 on `10.0.0.10`. The offline maintenance override removes both ports and the TLS and thumbnail mounts, grants write access to the key directory, mounts the backup directory and disables networking.
- The Docker test image on a host without Landlock reported 51 tests, 441 assertions, no failures or errors and two skipped kernel enforcement tests. The default launcher refused to start without Landlock. Local functional tests used the explicit `auto` setting with synthetic data.
- In an isolated Debian 6.12.117 Linux guest with Landlock ABI 6 and UID 10001, all five profile tests passed with 65 assertions, including both tests skipped on the Docker host. The tests checked the nested reader and FFmpeg profiles, restricted file access, executable restrictions and denial of media TCP connections and listeners. Ruby and Caddy also passed the HTTPS health check with Landlock required.
- The earlier installation check used six private host directories. The current installer adds a seventh directory for optional logs. An attempted second installation stopped without replacing data. Migration from five named Docker volumes preserved the local CA, left all five volumes in place and created a verified backup. The migration tests cover incorrect keys, links, an active store, directory ownership and contents.
- A Docker build from sources with execute bits removed restored the command-line scripts to mode `0755`. Invoking the setup tool through Ruby also worked on a script without execute permission. Chromium completed first setup, user creation, a password change and sign-in using ten-character passwords. Offline password recovery rejected nine characters and accepted ten.
- Client IP tests covered multiple IPv4 and IPv6 proxy networks, spoofed headers, malformed chains and both setup requests. A valid setup token rejected from a public address remained usable from a private address.
- A separate HTTPS proxy forwarded the browser hostname to the Docker viewer over HTTP/1.1 and verified its certificate using `nvr.internal`. Chromium completed setup, sign-in, a live WebSocket connection and sign-out. The Sessions page contained the forwarded test client IP. The proxy used the forwarding behavior of YouShallNotPass. The test did not run a YouShallNotPass installation.
- With the target IP routed to an isolated local test container, `https://10.0.0.10:3000/setup` returned HTTP 200 over HTTP/3, HTTP/2 and HTTP/1.1 with the generated CA verified. The HTTP URL returned 308 to the HTTPS URL. Chromium exercised setup, sign-in, a synthetic local camera, local and UTC timestamps, a 640 × 360 JPEG, playback, conversion, administration and sign-out. Repeat network and certificate checks on the actual LAN.

## Earlier test results for the two-container deployment

- The test environment ran Docker on Linux x86-64 with Ruby 3.3.14 and FFmpeg 7.1.6. Both Compose configurations were checked. The separate test image passed 30 tests with 258 assertions and no failures or skips. This count excludes the optional network fixtures.
- A separate integration test used Samba and NFS-Ganesha on an isolated Docker network. For each of SMB, NFSv3, and NFSv4, the viewer read one synthetic MP4 and one synthetic MKV. Running as UID 10001, it generated six 640 × 360 JPEGs with permissions `0600`. After a restart, the paths and modification times were unchanged. The setup page then returned HTTP 404.
- Chromium used an isolated, locally trusted test CA. The browser test covered setup, sign-in, connection testing, saving all three cameras, MP4 playback, MKV conversion, administrative pages, edit locking, and sign-out. A request for bytes 100 through 199 returned HTTP 206 and exactly 100 bytes. Changing the saved SMB camera's time zone to UTC while keeping the same destination did not require re-entering the SMB password.
- A viewer account saw two recordings from its one assigned camera. The service denied a request for another camera's thumbnail, a download of the original without permission, and an attempt to delete the camera.
- For `20261005/063601.mkv`, an account set to `Europe/Vienna` saw 06:36:01 when the camera also used Vienna time and 08:36:01 when the camera used UTC. Automated tests also cover midnight, the missing spring hour, and the repeated autumn hour during daylight saving time transitions.
- Caddy served the home page with a verified certificate chain and HTTP 200 over HTTP/3 (QUIC), HTTP/2, and HTTP/1.1. The profile did not publish the internal Ruby service on the host. The rootless test network's gateway presented a shared client IP. Verify how client addresses are forwarded on the target system.

All test accounts, recordings, and cached content were synthetic. The restart check verified immediate availability. A long-running test spanning many scheduled 30-minute cycles remains outstanding.
