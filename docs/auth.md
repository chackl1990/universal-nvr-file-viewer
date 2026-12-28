# Sign-in and local recovery

## First-time setup

1. For a new installation, run `bash install.sh` from the directory containing [compose.yaml](../compose.yaml). The [installer](../install.sh) prepares the data directories, initializes the application and waits for the service to become healthy. Check that you are connecting to the right server. Use [HTTPS with a trusted certificate](http3.md) from the private network.
2. Open `/setup` after the last container restart. In a private terminal on the Docker host, run the following command from the project directory.

   ```sh
   docker compose exec app ruby /app/bin/appctl setup-token
   ```

   If you are already in the running app container's shell, run `ruby /app/bin/appctl setup-token` there instead. Keep the output confidential. Each new token replaces the previous one. It expires after ten minutes or when the service restarts, whichever comes first.
3. Enter the token in the **Setup token** field. Choose a username and an IANA time zone such as `Europe/Vienna`. Use a password manager to generate a random password of 10 to 256 characters and enter it twice. Select **Sign in** on the login page, then set up a second factor under **My account**.

The service issues tokens on demand through a local Unix socket in its private runtime directory. It closes the socket after creating the first account. That account has administrator privileges. Administrators cannot delete, disable or demote their own accounts.

If an older image reports `Permission denied` or `executable file not found` for `appctl`, use the Ruby command above. It works even when the script lost its executable bit during extraction. For an existing installation, run `bash upgrade.sh` from the updated project directory to rebuild the image with the correct executable bits. Keep the existing installation and its data.

Both the setup page and the encrypted setup action require a private or loopback source address. See [trusted reverse proxies](http3.md#trusted-reverse-proxies) before placing another proxy in front of Caddy.

## Roles and sessions

Administrators manage accounts, network rules and cameras. They can view every camera and download recordings. Viewers can access the cameras assigned to them. Administrators can grant each viewer permission to download original files. This permission controls the export feature. Anyone who can watch a video in a browser can also save the bytes they receive.

Changes to accounts, cameras, IP rules and other users’ sessions require your own password. Changing permissions, a password or a second factor signs the affected account out on every device. Sessions expire after 12 hours or when the service restarts.

The browser provides the device name. **Online** means that the browser has confirmed a WebSocket connection. The last access time includes automated requests. Neither indicator proves that a person is present. See [Live connections and editing](live.md).

The service hashes passwords with Argon2id using a random 16-byte salt, 32 MiB of memory, three passes and one thread per verification. The encrypted state file stores these hashes and TOTP secrets. The service keeps only hashes of random session tokens in memory.

## Second factor

Enter the displayed key directly into a trusted authenticator app. You have five minutes to confirm enrollment. Use six digits, SHA-1 and a 30-second interval. Synchronize the clocks on both devices.

Confirmation consumes the current code. Wait for the next code before signing in again. The app displays eight recovery codes once. Store them securely, separately from your password. After password verification, each recovery code can replace a TOTP code once.

## Sign-in limits and IP rules

A failed verification triggers a five-second wait. The service applies short-term limits separately to each account, each network and the service as a whole. Network limits apply to an individual IPv4 address or an IPv6 /64 prefix.

Five consecutive failed sign-ins from the same IP address block new sign-ins from that address until an administrator removes the block. Completing a successful sign-in before the fifth failure resets the count for that address.

- A soft block (`soft`) prevents new sign-ins.
- A hard block (`hard`) also denies access from existing sessions.
- An exception (`allow`) for an individual address or a small CIDR range takes precedence over both types of block. Authentication and short-term limits still apply.

Behind a reverse proxy, verify which address the service sees before creating rules.

## Local recovery

If no other administrator can remove the block or reset the account, restrict external access to the installation. Run `docker compose stop app` from the project root. The [maintenance override](../dockerbuild/compose.maintenance.yaml) disables networking and mounts `./data/backups` at `/backups`. It needs exclusive access to the existing state, configuration and keys.

| Task | Command |
| --- | --- |
| Show the installation ID and IP rules | `docker compose -f compose.yaml -f dockerbuild/compose.maintenance.yaml run --rm --no-deps app ruby bin/appctl rules` |
| Remove a specific block | `docker compose -f compose.yaml -f dockerbuild/compose.maintenance.yaml run --rm --no-deps app ruby bin/appctl unblock ID` |
| Reset the password of an existing, active administrator | `docker compose -f compose.yaml -f dockerbuild/compose.maintenance.yaml run --rm --no-deps app ruby bin/appctl reset-password NAME` |

Add `--reset-totp` to the password reset command only if both the second factor and the recovery codes are unavailable. Set up a new second factor immediately after signing in.

Verify the installation ID and the selected rule or account. To confirm a change, type `YES` in an interactive terminal. Before applying the change, the tool creates an encrypted backup, decrypts it and compares the contents with the original. The terminal hides password input.

Restart the service with `docker compose up -d --wait app`. Keep network access restricted while you test sign-in and the affected permissions. Record the recovery steps before restoring normal access.
