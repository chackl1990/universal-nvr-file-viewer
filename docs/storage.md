# Camera folders over SMB and NFS

The app reads network shares directly through Samba (`libsmbclient`) or `libnfs`. You can leave recordings on the NAS without mounting a share in Docker or granting extra Linux capabilities. Create a dedicated read-only account or a read-only export on the NAS. Restrict access to the camera folders. Use trusted file servers on a protected network and keep links to unrelated directories out of the shares.

## Configure a camera

Under **Cameras**, enter the share or export separately from the camera folder. Each camera can use its own folder and filename pattern on the same NAS.

| Setting | SMB example | NFS example |
| --- | --- | --- |
| Server | `nas.lan` | `192.168.10.5` |
| Share or export | `Cameras` | `/volume1/Cameras` |
| Folder | `Garden/North` | `Garden/North` |
| Account | `nvr-reader` | UID of the read-only account |
| Other settings | Password and optional domain | GID and NFS version 3 or 4 |
| Filename pattern | `%Y%m%d/%H%M%S` | `%Y%m%d/%H%M%S` |
| Extensions | `mp4, mkv` | `mp4, mkv` |

Enter a DNS name or IPv4 address for the server. Use a relative folder path without a leading slash. Leaving the folder blank scans the entire share. The scanner descends into subfolders, including directories named by date.

Both examples match `Garden/North/20260302/153000.mp4`. Under **Time in filename**, select **Local time** and the camera’s time zone if this file represents 15:30 on March 2, 2026 in that zone. Select **UTC** if the camera writes UTC timestamps. The viewer displays dates and times in your account’s time zone.

Select **Test connection and timestamp** before saving. The test reads one byte from the first nonempty recording with a configured extension and tries to parse its timestamp. The test has a 30-second timeout and leaves the index and saved settings unchanged.

## Protocol requirements

- **SMB 2 and 3** use TCP port 445. Leave both username and password blank for guest access if the server allows it. SMB 1 and automatic guest fallback for named accounts are disabled. Enforce encryption on the server if you need encrypted transport. Re-enter the password after changing the server, share, username or domain.
- **NFS** uses AUTH_SYS. Both UID and GID default to 65534. The export must accept the client address and source port seen by the NAS. NFS 3 requires rpcbind, mountd and the NFS service. For NFS 4, specify the export path from the NFSv4 pseudo-root. The server must support NFS 4.0. This client does not support Kerberos. AUTH_SYS provides neither strong authentication nor transport encryption. Restrict exports to the intended hosts and enable `root_squash`. If the server requires privileged source ports, prefer SMB.
- **Local storage** is available for tests only when `NVR_LOCAL_ROOT` explicitly points to an absolute directory. The reader skips symbolic links. Never use the system root as a test source.

## Synology DSM and NFS permission errors

With **AUTH_SYS** and **No mapping**, DSM checks the numeric IDs sent by the viewer. Leaving **UID** and **GID** blank sends `65534` for both. That identity may lack access even when DSM allows the client to mount the export. An explicit UID of `0` requests root privileges on the NAS. Even on a read-only export, this may expose recordings and other files that a dedicated reader cannot access. The viewer never retries with a more privileged identity.

Set **Server** to the NAS address. Restrict the read-only NFS rule in DSM to the Docker host's IP as seen by the NAS. Enter the DSM export path in **Share / export** and the relative camera path in **Camera folder**. A working mount on a different Linux host can use different numeric IDs for the processes reading files.

Choose one of these approaches. Both can be configured without SSH.

- **NAS-side mapping.** Leave **Optional NFS user and group IDs** blank. In DSM, open **Control Panel → Shared Folder → Edit → NFS Permissions**. If guest access is appropriate for this export, set **Squash** to **Map all users to guest** for the viewer host only. Check the effective permissions of the mapped account in File Station. Keep guest sign-in disabled and avoid mapping to admin. Guest file permissions may also apply to other clients or services using the same account. For private recordings, prefer a dedicated reader if guest access would be too broad.
- **Dedicated read-only account.** Use a non-root NAS account with permission to read the recordings. DSM Task Scheduler can run `id` once as that account. Enter its numeric UID and primary GID under **Optional NFS user and group IDs**. The viewer sends no supplementary groups.

The effective account needs permission to traverse the parent folders, list and traverse camera and date folders, and read recordings. Check inherited permissions on existing files. Select **Test connection and timestamp** again. A full scan skips NFS subfolders that deny access and reports a warning. A denied camera folder prevents the scan.

## Operation and limits

For each remote directory scan or requested byte range, Ruby starts a short-lived reader. A private pipe carries the configuration and credentials for that operation. The reader opens files read-only and returns chunks of up to 128 KiB. File server URLs stay on the backend. The Docker build compiles the native reader from `app/lib/storage/reader.c`.

Connection setup, including DNS resolution, has a five-second timeout. The app scans large archives in the background. Each scan has a 30-minute limit so a stalled file server cannot indefinitely delay the next scheduled scan. The network libraries use a 30-second response timeout. During playback, each block has a 30-second deadline, including transfer to the pipe. An interrupted read reports an error even if the reader has already returned part of a listing or recording.

Paths must use UTF-8. Limits are 32 subdirectory levels, 255 bytes per name and 3,500 bytes per relative path. The reader rejects backslashes, control characters and `.` or `..` path segments. SMB also rejects colons, asterisks and question marks. The file server supplies file sizes and modification times. If a camera is still writing a recording, the next scan may be needed to pick up changes.

## Testing with network shares

From `/app` in the [test image](landlock.md#verification-and-limits), `ruby -Ilib test/storage_test.rb` checks local paths, links, byte ranges, invalid settings and unreachable shares. Set `NVR_STORAGE_TEST_FILE` to enable the additional network integration test.

Create a separate folder named `Courtyard #4` on each isolated test share. Add exactly the two files below. The test uses their names to exercise path handling. Each file contains ten bytes of text with no trailing newline. The test does not run FFmpeg.

| Path relative to `Courtyard #4` | File contents |
| --- | --- |
| `20260302/153000.mp4` | `0123456789` |
| `20260302/173000_ü%20.mp4` | `1234567890` |

Keep the camera settings in a protected JSON file outside the repository. Add credentials for a dedicated SMB test account only if required. For NFS-Ganesha with MEM-FSAL, set `MEM { Inode_Size = 1114112; }` so the server retains the file contents. For NFS 3, also provide rpcbind and mountd.

```json
[
  {"protocol":"smb","host":"test-server","share":"My Videos","folder":"Courtyard #4"},
  {"protocol":"nfs","host":"test-server","share":"/videos","folder":"Courtyard #4","nfs_version":3},
  {"protocol":"nfs","host":"test-server","share":"/videos","folder":"Courtyard #4","nfs_version":4}
]
```

Attach the test container to the isolated fixture network and mount the JSON file read-only at `/run/fixtures/cameras.json`. Run `NVR_STORAGE_TEST_FILE=/run/fixtures/cameras.json ruby -Ilib test/storage_test.rb`. The test checks the file listing, a complete transfer, two byte ranges and the error for a range that extends past the end of a file. Read-only access to the test shares is sufficient.
