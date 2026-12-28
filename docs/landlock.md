# Linux Landlock confinement

The container starts Caddy and the Ruby web service as separate processes. The launcher in [app/lib/landlock.c](../app/lib/landlock.c) gives each process a different set of filesystem permissions. Ruby uses [app/lib/sandbox.rb](../app/lib/sandbox.rb) to start the storage reader and FFmpeg under additional restrictions. Child rules can only narrow the permissions inherited from the web service.

## Check the deployment host

The [installer](../install.sh) checks Landlock before initializing the application. To inspect the kernel independently, run these commands from the project root. The disposable container does not mount any host data.

```sh
docker build -f dockerbuild/Dockerfile -t nvrviewer:landlock-probe .
docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges:true nvrviewer:landlock-probe /app/bin/landlock --abi
```

The command prints the available Landlock ABI as a number. A result of `0` means the kernel or container runtime reported `ENOSYS` or `EOPNOTSUPP`. An unexpected error such as a denied system call with `EPERM` exits with status 125. A version number alone cannot confirm that every rule can be installed. Start the service and check its health as well.

The **System** page shows the web service's active Landlock ABI. The launcher overwrites `NVR_LANDLOCK_ABI` after applying the profile and reports `0` if explicit compatibility mode started the service without Landlock.

| Reported ABI | Protection available to this viewer |
| --- | --- |
| 0–2 | Insufficient for the service profiles. File truncation control requires ABI 3. |
| 3 | Filesystem rules, including restrictions on file truncation and moving files between directories. |
| 4 | Also blocks TCP connect and bind operations in the media profile. |
| 5 | Also restricts device-specific ioctl operations. |
| 6 and later | Also restricts signals and abstract Unix socket connections from media and reader processes to processes outside their Landlock domain. |

**The default is `NVR_LANDLOCK=required`.** The launcher refuses to start a service on ABI 0–2. Select a host kernel and container runtime with Landlock support. Check the host's Linux security module configuration and runtime security policy if the reported ABI is lower than expected. Avoid privileged containers and blanket removal of the runtime's syscall filter.

For isolated compatibility tests, explicitly setting `NVR_LANDLOCK=auto` allows startup without Landlock on unsupported kernels. The launcher writes a warning to standard error. **In this fallback mode, Landlock provides no separation between the service processes.** On supported kernels, `auto` installs the same rules as `required`. A failed ABI query, missing mandatory path, rejected rule, or failure to apply the policy stops startup in either mode. The only accepted settings are `required` and `auto`.

## Profiles

The launcher accepts `/app/bin/landlock PROFILE COMMAND [args...]`. The supervisor selects the profile and command. It never uses an HTTP parameter for either value. Before execution, the launcher enables `no_new_privs` and closes inherited descriptors above standard input, output, and error. The rules grant access to the ELF interpreter, runtime libraries, and the specific system files each role needs.

| Profile | Application access | Network behavior |
| --- | --- | --- |
| `web` | Ruby can read `/app` and `/keys`, write to `/data/state`, `/data/cams`, `/data/logs`, `/config`, and `/tmp`, and read `/proc/self/status` and `/proc/self/io` for the System page. It can start the launcher, storage reader, timeout utility, and FFmpeg. It cannot read `/tls` or `/backups`. | The Ruby HTTP service binds to loopback. Its children need to reach camera shares. The web profile places no additional TCP restrictions on them. |
| `proxy` | Caddy can read `/app/Caddyfile` and manage certificates and configuration under `/tls`. It cannot read account data, keys, backups, application configuration in `/config`, or the setup directory under `/tmp/nvr`. | Caddy accepts HTTPS and QUIC traffic and forwards approved routes to the loopback HTTP service. |
| `media` | The timeout utility and FFmpeg receive the recording and destination through standard descriptors. They have no path access to the application, its data directories, or `/tmp`. | ABI 4 and later deny TCP connect and bind. The application also restricts FFmpeg input protocols. |
| `reader` | The native reader receives connection details through a pipe. It can execute its own binary and read required system files, including name resolution and Samba configuration. It cannot read persistent application directories or `/tmp/nvr`. | The reader needs outbound access to SMB and NFS servers. Restrict destinations at the network boundary. |

For local tests, `NVR_LOCAL_ROOT` can grant the web service read access to an additional directory. Use a canonical absolute path to a separate test directory. The launcher rejects the filesystem root, protected mount paths, and several system directories. Leave this variable unset for NAS access. Never mount sensitive directories underneath an allowed tree.

## Verification and limits

Run the profile tests on the deployment kernel using a disposable test image.

```sh
docker build -f dockerbuild/Dockerfile --target test -t nvrviewer:test .
docker run --rm --network none nvrviewer:test ruby -Ilib:test test/landlock_test.rb -v
```

The tests cover invalid settings, default refusal on unsupported hosts, explicit fallback, and a real FFmpeg transfer via standard descriptors. The filesystem and nested process checks require ABI 3 or later. TCP checks require ABI 4 or later. A skipped enforcement test leaves that protection unverified. For a deployment check, also exercise the HTTPS health check, sign-in, storage connection test, thumbnail generation, and playback with the default `required` mode.

Caddy may log a warning about reading `/proc/self/mountinfo` while detecting CPU limits. The proxy profile intentionally denies this access. Verify service health and the active ABI on the System page.

Landlock limits specific operations. It does not hide every filename or metadata field, revoke access to already opened files, or prevent all interprocess communication. TCP rules do not cover UDP or pathname-based Unix sockets. The profiles share an operating system account. The supervisor, separately launched maintenance tools, and Docker health checks are trusted processes outside these four profiles. The health check needs the public root certificate from the TLS directory. Keep control of Docker and host access restricted, preserve the read-only container filesystem and dropped capabilities, and protect each directory under `./data` on the host.
