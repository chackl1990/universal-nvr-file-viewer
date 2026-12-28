# App-Base v22 review of engineering principles and practices

The viewer runs as a Ruby web service for one installation with multiple accounts. After setup, an authorized user can select a camera and play a recording while the service generates more thumbnails. The NAS holds the original recordings. This review covers the development version and distinguishes implemented features, test evidence, and outstanding release criteria.

## 01 Engineering principles

| Topic | Implementation | Limitations and remaining checks |
| --- | --- | --- |
| Edit locks | `Store#update` serializes writes. `Cameras.configure` and `Auth#existing` check the revision the editor loaded. `Live#reserve` grants an exclusive lease to a tab and its connection. WebSocket confirmations renew it. Closing the connection or missing confirmations for 30 seconds releases it. | Test recovery after prolonged browser suspension on the devices that will run the viewer. |
| CPU and memory | `Library` waits for events and scheduled work. One background thread indexes files and another renders thumbnails. The limit is 64 cameras, with 50,000 recordings per camera by default. `Media` allows four concurrent streams and one conversion. | The server retains up to four sorted listings in memory for matching requests. The per-camera limit alone cannot guarantee that all indexes will fit in the NAS's memory. Measure long-term use, backlogs, and overload on the target hardware. |
| Double clicks and repeated submissions | A single-use challenge in `Channel` prevents replay of the same message. The writer checks names and revisions under the same lock. | A submission with a new challenge starts a new operation. The application lacks persistent operation IDs for returning the original result after a connection loss. The synchronized test with 20 native HTTP POST requests remains outstanding. |
| Unique names | The app trims account and camera names, normalizes them to Unicode NFC, and rejects case-insensitive duplicates. Separate camera entries can interpret the same source differently. | The app does not reserve names while the user is typing. |
| Jobs and restart recovery | The recording ID depends on the camera, revision, path, size, and modification time. On restart, `Library` rescans the archive and generates missing thumbnails. `Storage` and FFmpeg enforce time limits. | Queue order and errors are transient. There is no persistent job list with pause, skip, and cancel controls. A slow scan delays other cameras. A replacement file with the same size and timestamp may go undetected. |
| Deletion and confirmation | Deleting an account or camera requires confirmation, current permissions, the correct revision, and the acting user's password. Remove camera assignments from all accounts before deleting the camera. Original recordings are read-only. | The viewer lacks a complete impact preview and separate signed approval for a batch of deletions. Handle privacy-related erasure requests and backups separately. |
| Tenants and roles | The single installation supports `admin` and `viewer` roles, camera assignments, and a separate download permission. The server rechecks access for each block it streams. | Multi-tenancy and permission previews are outside this deployment model. Users who can play recordings can capture the media they receive, even when downloads are disabled. |
| Modules and business rules | `Web` and `Channel` handle HTTP communication. `Auth` and `Cameras` enforce rules. `Store` persists changes. `Library` coordinates `Storage`, `Thumbnail`, and `Media`. A native file server client runs during a scan or media transfer. | The Ruby modules share a process and permissions. FFmpeg and the file server client run in separate processes under the same operating system account. There is no central mechanism for disabling features and canceling their jobs at runtime. |
| SSD use and persistence | The encrypted state file, key, and installation marker are separate. The writer creates a temporary file and renames it to replace the state file. Sessions and indexes live in memory. Video input uses bounded buffers and pipes. The host directory `./data/cams` holds unencrypted JPEG thumbnails that the service can regenerate. | The admin panel shows process write counts in bytes and a configurable warning threshold. Physical SSD wear requires separate measurement. Local test sources passed symlink and hard link checks. Coverage of all bind mounts, backups, and NAS filesystems is incomplete. |
| Security | The backend checks permissions, limits login attempts, uses single-use challenges, encrypts messages and stored state, compares the browser origin with the request host, and uses read-only storage adapters. See the [security and privacy review](security-review.md). | Configure only trusted NAS destinations. The application has no site-wide outbound firewall and cannot guarantee that a DNS name always resolves to the same IP address. Limit plain HTTP to trusted, isolated networks. For other access, use an [HTTPS reverse proxy](http.md#trusted-reverse-proxies). |
| Startup and page load times | Scans run in the background. Lists return up to 24 results per page. The client can request thumbnails separately. The app can report source access errors for individual cameras. | The first page for a camera depends on its initial scan. Measure cold start to the first visible recording, stalled servers, and concurrent navigation by multiple users on the target hardware. |
| Trade-offs | Direct access avoids mount privileges and opens a new connection per scan or byte-range request. The in-memory index reduces persistent writes. The JPEG cache avoids repeated decoding. | Restarting requires a new scan. Generating thumbnails for every recording consumes more bandwidth and storage than generating only the visible thumbnails. |

## 02 Engineering practices

| Topic | Implementation and evidence | Remaining work and scope |
| --- | --- | --- |
| Decision record | The app uses [libnfs and libsmbclient](storage.md) to read from the NAS. It needs neither a privileged container nor mounts for the camera folders. The PHP application can remain separate. | Check throughput when seeking frequently and measure how long a full scan takes. Use synthetic sources until the NAS configuration is suitable. |
| Development brief | The Ruby service runs with Docker Compose. Selecting a recording is the first task after setup. Preserve accounts, cameras, keys, and installation state. Thumbnails can be regenerated. | The number, size, and retention period of actual recordings are unknown, as are the target hardware's RAM, CPU, and write budgets. |
| Release checklist | The table below covers criteria P01 through P15. Tests include sessions, storage adapters, and FFmpeg. | The target system still needs a release review, particularly comprehensive failure simulation, independent security review, and usability testing. |
| Git, versions, and licenses | The repository and TweetNaCl licenses are included. The Docker build lists the runtime packages. | Before publication, prepare a full license inventory including transitive dependencies, a software bill of materials, required source offers, a fixed release version, and signed checksums. |
| Measurement example | The benchmarks below cover indexing and the first page of results. | The example in the guidelines concerns another service and cannot serve as a baseline for this viewer. |
| Measurement protocol | Two synthetic runs used the same data volume. | A reliable comparison against the PHP version and testing on a specific NAS remain outstanding. |
| Migration and project documentation | The original `YYYYMMDD/HHMMSS.mp4` layout works directly. A fresh installation has its own state, key, and accounts. Configure cameras manually and explicitly reassign permissions. | The viewer does not import PHP sessions, password files, or cached thumbnails. Keep the previous PHP service and its private data separate for rollback. Never share state files between the two applications. |
| Platform-specific practices | The server runs in a Linux container. Clients use a browser. File server scans and thumbnail work run in the background. | There are no native packages for desktops, mobile devices, or routers. Test the intended NAS architecture separately. |
| Test report | The results below come from tests against synthetic shares. | The template tests from the guidelines provide no evidence about this application. |
| Simulation and release | Tests use isolated Samba and Ganesha servers with synthetic names and content. The Docker test stage keeps tests separate from the runtime image. | The build is unsigned. Remaining checks include scanning the repository history and image layers for secrets, an independent comparison build, and a restore on the target system. |
| Index of supplementary topics | The review connects each relevant topic to its modules and specialized tests. | The index is a navigation aid. A complete review of all operational features and user interface functions remains outstanding. |
| Mandatory engineering principles | The table below records the status of each criterion. | Gaps identify missing features and evidence. |

## Release criteria

| ID | Status |
| --- | --- |
| P01 | The service acquires an exclusive lock on the data directory at startup. |
| P02 | Users can revoke one session or all sessions for an account. |
| P03 | Login attempts and sensitive changes have separate capacity limits before password verification. |
| P04 | The editor protects administrators against blocking their own access or losing their role. A complete connectivity check and rollback process for administrative access changes is still missing. |
| P05 | Startup fails if the key, state, or installation marker is missing. Only `bash install.sh` runs initialization during installation. The upgrade path verifies the existing state. |
| P06 | Connection setup has a five-second timeout. Scans and video blocks have separate deadlines. See [storage access](storage.md). |
| P07 | HTTP responses use `no-store` to prevent reuse of private responses from a browser cache. |
| P08 | Each storage access runs in a separate process. Accounts never share a connection pool. |
| P09 | Individual benchmarks appear below. The target hardware has no validated baseline yet. |
| P10 | On request, `Operations#snapshot` compares process writes against `NVR_DAILY_WRITE_MIB`. The counter starts at process launch or resets on a new calendar day. A rolling 24-hour device budget and external historical data remain unavailable. |
| P11 | The troubleshooting table below covers initial checks. Test further failure scenarios on the target device. |
| P12 | The documentation references modules and tests. An immutable source revision for release remains outstanding. |
| P13 | A separate test build is available. The final package still needs a signed digest. |
| P14 | Tests cover individual failures, including unreachable shares. A systematic failure matrix and power loss at transaction boundaries remain untested. |
| P15 | Full testing with keyboard, touch, and assistive technologies remains outstanding. |

## Benchmarks and integration tests

The storage tests ran in a Debian 13 Linux container on x86-64 with Ruby 3.3.14. Without network fixtures, `app/test/storage_test.rb` passed four tests with 44 assertions. With [the optional network fixtures](storage.md#testing-with-network-shares), five tests passed with 64 assertions. The servers were Samba with a test account and NFS-Ganesha 6.5 with a RAM filesystem for NFS 3 and 4.0. A separate run as UID/GID 10001 verified directory listings and byte ranges for all three protocols.

The initial files contained short, known byte sequences. A second check used DNS names on an internal Docker network and transferred two synthetic recordings, a 168,783-byte MKV and a 169,008-byte MP4. All six transfers matched the SHA-256 checksum of the corresponding original. The [media tests](thumbnail.md) cover thumbnail generation separately.

The benchmark used one camera, 1,000 synthetic files in tmpfs, sequential recording times starting at 00:00:00, and the `Europe/Vienna` time zone. Each run included a warm-up followed by eight full calls to `Library#discover` and 50 calls to `Library#list` as an authorized viewer. The checks verified 1,000 results, 24 items on the first page, and the timestamp of the first item. The environment also ran other workloads. All times are in milliseconds. The table uses the upper median and the nearest-rank method for p95.

| Run | Operation | Minimum | Median | p95 | Maximum | Median CPU time |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | Index | 164.44 | 306.36 | 1,050.25 | 1,050.25 | 284.87 |
| 1 | List | 1.46 | 7.71 | 44.50 | 84.57 | 7.71 |
| 2 | Index | 249.34 | 404.26 | 1,005.79 | 1,005.79 | 404.26 |
| 2 | List | 4.07 | 17.32 | 37.30 | 113.26 | 17.32 |

Ruby's `Benchmark.measure` timed each method. According to `/proc/self/status`, process RSS started at 34,132 KiB in both runs and ended at 35,900 and 35,956 KiB respectively. The wide variation limits the conclusions that can be drawn. These measurements exclude HTTP, browser rendering, the network, FFmpeg, idle behavior, long-term memory use, and physical SSD writes.

## Troubleshooting

Identify the running container, its image, and the affected camera first. Keep credentials and private recordings out of issue reports.

| Symptom | First checks |
| --- | --- |
| The service fails to start | Check the bind mounts under `./data`, the key, the installation marker and whether a second process is running. Never reinitialize an existing installation. |
| The viewer cannot read a share | Check the NAS read-only account, export path, protocol version, network route, and permitted client address against the [storage guide](storage.md). |
| The list is empty | Check camera assignments, file extensions, relative subfolders, and active filters. If a date is missing, test the time zone and pattern with a synthetic filename. |
| A recording has no thumbnail | Check duration, codec, MP4 index layout, and black or corrupt source frames against the [thumbnail guide](thumbnail.md). |
| Load is high after restart | Check the initial scan and active FFmpeg jobs separately. Review file counts, sizes, and available tmpfs space. |
