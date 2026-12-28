# HTTP and reverse proxies

Puma serves the Ruby application directly over HTTP/1.1. Compose publishes one TCP port, `3000` by default. The page, application requests, video streams, downloads and WebSocket upgrades use the same listener. Puma has no HTTPS listener or redirect in this deployment.

## Direct LAN access

Set the Docker host's LAN IP and leave the proxy list empty in `.env`. For example, on a host at `192.168.1.50`, use the following settings.

```dotenv
NVR_BIND=192.168.1.50
NVR_PORT=3000
NVR_TRUSTED_PROXIES=
```

Use `http://192.168.1.50:3000/setup` for [first-time setup](auth.md#first-time-setup) and `http://192.168.1.50:3000/` to sign in. You may substitute a DNS name that resolves to the same host. The server checks the browser's origin against the current request without requiring a configured hostname.

**Keep plain HTTP on a trusted, isolated network.** Session cookies, WebSocket messages, native playback streams and downloads cross the network in clear text. Application messages use NaCl Box, but an active attacker could replace the page, scripts or public key on an HTTP connection. For other networks use an HTTPS proxy with a protected path to Puma.

Browsers generally disable service workers on HTTP LAN addresses. Playback uses a temporary stream URL bound to the session, client address, recording and operation. WebSockets use `ws://` on HTTP pages and `wss://` on HTTPS pages.

## Trusted reverse proxies

For example, a proxy connecting from `192.168.1.5` can publish `https://camera.example.org/` and use `http://192.168.1.50:3000` as its upstream. Set `NVR_TRUSTED_PROXIES=192.168.1.5` in the viewer’s `.env`. Restrict the upstream port to the proxy if all clients use that route.

1. Serve the viewer at the root of a dedicated hostname. Manage HTTPS certificates at the proxy. Use HTTP/1.1 to reach Puma.
2. Preserve the browser's `Host`, including any nonstandard external port. Pass `Origin` unchanged when present. The viewer checks the request origin for API calls, WebSocket upgrades and streams that include this header.
3. At the first trusted proxy, discard client-supplied forwarding headers. Set `X-Forwarded-For` to the actual source address and `X-Forwarded-Proto` to the browser’s scheme. For an HTTPS site, use `X-Forwarded-Proto: https` so the viewer recognizes HTTPS and marks the session cookie `Secure`. Each additional trusted proxy should append its verified peer IP to the address chain and preserve the original scheme.
4. Forward [WebSocket upgrades](live.md) on `/live`, including `Connection: Upgrade` and `Upgrade: websocket`. Keep the connection open. Forward cookies, request bodies and range headers. Disable caching for the viewer and response buffering for streams so playback starts promptly and the proxy avoids temporary video files.
5. Apply the settings with `docker compose up -d --force-recreate --wait app`. Sign in through the proxy from two devices. Check the client addresses in **Sessions**, confirm that each tab connects to `/live`, then test playback, seeking and an authorized download.

List only proxy addresses **as seen by Puma**. A comma-separated list may include multiple dedicated proxy IPs and CIDR ranges. For example, the following configuration trusts two individual addresses and two proxy networks.

```dotenv
NVR_TRUSTED_PROXIES=192.168.1.5,192.168.1.6,172.16.8.0/28,fd42:20::/64
```

The viewer determines the immediate peer from the socket. For trusted peers, it reads `X-Forwarded-For` from right to left, skips trusted hops and uses the first untrusted IP as the client. If `X-Forwarded-For` is absent, the viewer accepts a single `X-Real-IP` from a trusted peer. Missing client addresses, malformed chains or chains with only trusted addresses fail with HTTP 403. Forwarding headers from other peers are ignored.

A trusted peer can report a different client identity. Avoid trusting ordinary clients, their entire LAN, a shared NAT gateway or a Docker bridge used by other containers. Rootless Docker and NAT can hide client addresses. Enforce access restrictions on the host or proxy if the viewer sees all clients as one gateway.

## Fix a 403 on both pages

If `/` and `/setup` both return 403 on direct access, remove any old `NVR_TRUSTED_PROXY` setting, set `NVR_TRUSTED_PROXIES=` in `.env` and check for exported variables overriding that file. Recreate the service and check the effective list.

```sh
docker compose up -d --force-recreate --wait app
docker compose exec -T app printenv NVR_TRUSTED_PROXIES
```

For direct access, the second command should print a blank line. Through a proxy, check that the list contains only the intended proxies and that the proxy sends the actual client address.

Both loading and submitting setup require a loopback, private IPv4 (RFC 1918) or unique local IPv6 client address. Submission also requires a one-time token. After the first account is created, `/setup` returns 404. Use `/` to sign in.

## Verification

Run the following commands on the Docker host, substituting your address and port.

```sh
docker compose ps
docker compose exec -T app /app/bin/probe
curl --http1.1 --fail --show-error --silent --output /dev/null \
  --write-out 'HTTP %{http_version} / %{response_code}\n' http://192.168.1.50:3000/
```

Expect a healthy container, a successful silent probe and `HTTP 1.1 / 200`. The probe connects to `/ready` on container loopback. Use `/` for an external reachability test.

## Upgrading from HTTPS

- Review the [upgrade procedure](../README.md#upgrade-an-existing-installation) and take a backup first. For older multi-container installations, stop the old deployment with its original Compose files before updating. Keep its volumes intact. Remove obsolete service overrides, custom origin settings and trusted proxy entries for retired containers.
- Restrict the TCP port before starting the new service. Close any old UDP rule for the viewer. If you have an external HTTPS proxy, keep the same browser URL and switch the upstream to plain HTTP. Otherwise update bookmarks to `http://`.
- If the browser insists on HTTPS because of a site policy, use a separate LAN hostname or an HTTPS proxy. Sign in again after restarting. HTTP uses `nvr_session`, while HTTPS via a trusted proxy uses `__Host-nvr_session`. Browsers withhold old `Secure` cookies on HTTP. You can remove them from the site settings.
- The service leaves previous certificate directories and volumes unused. Keep them protected, particularly any private CA keys. After the rollback period, remove obsolete CA trust entries from client devices if no other service relies on them.
