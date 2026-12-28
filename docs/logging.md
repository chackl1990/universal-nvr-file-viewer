# Container logs

Run `docker compose logs --tail=100 -f app` to follow the viewer. The Ruby logger formats application diagnostics with a UTC timestamp, severity, source and English message. Docker receives warnings, errors and critical events on standard error. Debug and info messages are excluded from the console, including on installations that previously selected `NVR_LOG_LEVEL=info`.

```text
2026-12-28 16:00:00 UTC [WARN]  [library.rb] - Camera scan incomplete. Check the camera status in the administration panel.
```

For this warning, open **Cameras**, check the affected camera and use **Test connection and timestamp**. Use `docker compose ps` to check service health.

## Settings

The following defaults in [Compose](../compose.yaml) keep application log files disabled.

```dotenv
NVR_LOG_LEVEL=warn
NVR_LOG_FILE=false
NVR_LOG_RETENTION_DAYS=30
```

- `NVR_LOG_LEVEL` sets the minimum severity. Choose `debug`, `info`, `warn`, `error` or `critical`. The legacy value `fatal` means `critical`. An unknown level falls back to `warn`. The console always has a minimum level of `warn`.
- `NVR_LOG_FILE=true` enables daily files. For detailed diagnostics temporarily use `NVR_LOG_LEVEL=debug` with file logging enabled. Check today's file for transfer starts, completions, interrupted streams and failed previews. Seeking or closing a player can interrupt a transfer normally.
- `NVR_LOG_RETENTION_DAYS` sets the number of UTC calendar days to retain, including today. Use a positive integer. An invalid value falls back to 30. A value of 1 keeps only the current day.

Edit `.env` and run `docker compose up -d --wait app` to apply settings. When upgrading the code, use `bash upgrade.sh` first so the installer can prepare the private log directory and build the updated service.

## Daily files and retention

The service writes `/data/logs/YYYY-MM-DD.log` in the container, corresponding to `./data/logs/YYYY-MM-DD.log` on the host. A file is created when the first matching entry arrives. At midnight UTC and on startup, the service compresses previous days to `.log.gz` and deletes daily files and archives outside the retention window. This also covers files named `nvr-YYYY-MM-DD.log` from earlier versions. Rotation runs even on quiet days. With file logging disabled, the service leaves existing files untouched.

The directory must be private (`0700`). Log files must be regular files with one link, owned by the service account and accessible only to that account (`0600`). An unsafe or unwritable output disables file logging until restart. A compression failure leaves the source available. If both a plain file and an archive already exist for one date, the service preserves both until retention expires.

## Privacy

The logger uses predefined messages and may include the exception class. It omits exception text, backtraces, addresses, credentials, request data, camera names and recording paths. Diagnostic files and gzip archives are unencrypted. Protect the host directory and monitor available disk space.

Docker's own logging driver may persist console output independently. These settings apply to the viewer's diagnostic files. The encrypted account and administration audit history remains separate.
