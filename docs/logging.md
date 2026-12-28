# Ruby service logs

Run `docker compose logs --tail=100 -f app` to follow the viewer. Ruby reports startup, shutdown and operational errors by default. Each line contains a UTC timestamp, severity, source script and an English message. Debug and info go to standard output. Warnings, errors and fatal events go to standard error. Caddy and the container launcher produce their own messages.

## Settings

Edit `.env` and apply the changes with `docker compose up -d --wait app`. When upgrading from an earlier release, run `bash upgrade.sh` first so the installer can prepare the new private log directory.

| Variable | Default | Effect |
| --- | --- | --- |
| `NVR_LOG_LEVEL` | `info` | Minimum severity. Choose `debug`, `info`, `warn`, `error` or `fatal`. An unknown level falls back to `info`. |
| `NVR_LOG_FILE` | `false` | Set to `true` to copy Ruby diagnostics to a daily file as well. |

For playback issues, temporarily select `debug`, reproduce the problem and check for a transfer start, completion or early disconnect. Seeking or closing a player can interrupt a transfer normally. Warnings identify busy transfer slots, storage failures and conversion failures. Return to `info` after testing.

## Privacy and daily files

The Ruby logger uses predefined messages and may include the exception class. It omits exception text, backtraces, addresses, credentials, request data, camera names and recording paths. The encrypted account and administration audit history remains separate. Review other container output before sharing it.

Daily files use `./data/logs/nvr-YYYY-MM-DD.log` on the host and `/data/logs` in the container. A new file starts with the first entry on each UTC day. The service requires a private directory (`0700`) and single-link regular files (`0600`) owned by the service account. If a file is unsafe or unwritable, the logger reports the problem once and continues on the console. Correct the permissions or free disk space, then restart the service to retry.

Daily files are plain text and stay outside encrypted backups. Monitor disk usage and apply your own retention policy. The viewer does not delete old log files.
