# HTTPS and HTTP/3 with Caddy

The optional Caddy container handles TLS and QUIC for LAN access. It listens on port 443 over **both TCP and UDP**. Browsers can start with HTTP/2 or HTTP/1.1 over TCP. Caddy advertises HTTP/3 using `Alt-Svc`. If UDP is blocked, HTTPS remains available over TCP. [WebSocket connections](live.md) use the secure endpoint at `/live`.

## Choose the address

Use Docker Compose v2 with support for `!reset`. This configuration was tested with Compose 2.40.3 and Caddy 2.11.9. Review the existing `.env` file in the project directory. By default, Caddy listens on `127.0.0.1:443` for `https://localhost`.

For a NAS, adapt the example below to your network. On each client, the DNS name must resolve to the selected IP address of the Docker host. Restrict firewall access to the intended network.

```dotenv
NVR_BIND=192.168.10.20
NVR_ORIGIN=https://camera.home.arpa
NVR_HTTPS_PORT=443
```

- If port 443 is busy or blocked, set both `NVR_HTTPS_PORT=8443` and `NVR_ORIGIN=https://camera.home.arpa:8443`. Allow TCP and UDP on the same port. Use the HTTPS URL directly because this profile has no HTTP redirect listener.
- Set `NVR_ORIGIN` to the exact HTTPS origin used by the browser. Omit the path, trailing slash and explicit default port `:443`. Replace any previous HTTP value. The app checks the origin during sign-in and sets secure cookies.
- If the Docker subnet `172.30.254.0/28` conflicts with an existing network, set `NVR_PROXY_PREFIX` to the first three octets of an unused private subnet. Caddy and the app use addresses ending in `.2` and `.3` respectively. Check for overlaps with NAS and camera networks as well.

## Start the services and trust the certificate

Run all commands from the project directory. For this deployment, specify **both Compose files** in every command. This keeps the Ruby service’s port private. When switching an existing installation to Caddy, keep its project name and application volumes.

```sh
docker compose -f compose.yaml -f compose.http3.yaml config --quiet
docker compose -f compose.yaml -f compose.http3.yaml build app
# Run the next command only for a new installation with empty volumes.
docker compose -f compose.yaml -f compose.http3.yaml run --rm maintenance ruby bin/maintenance init
docker compose -f compose.yaml -f compose.http3.yaml up -d
docker compose -f compose.yaml -f compose.http3.yaml ps
```

Caddy starts once the app passes its internal readiness check. Its local certificate authority (CA) issues and renews the server certificate automatically. No public ACME account is required.

1. Copy the **public root certificate** to a new, protected location on the Docker host and display its fingerprint.

   ```sh
   docker compose -f compose.yaml -f compose.http3.yaml cp caddy:/data/caddy/pki/authorities/local/root.crt "$HOME/nvr-root.crt"
   openssl x509 -in "$HOME/nvr-root.crt" -noout -fingerprint -sha256
   ```

2. Transfer the certificate to the intended clients over a trusted channel. Compare its fingerprint on each client with the one on the Docker host. Add it to the browser or operating system’s trusted root certificates only on those devices. This CA can issue certificates for other hostnames, too. Keep private keys in the separate `caddy_data` Docker volume and restrict access to that volume. If you replace the CA, remove the old root certificate from the clients’ trust stores.
3. Open the configured HTTPS address and verify that the browser shows no certificate warnings. For a new installation, open `/setup`, then run `docker compose -f compose.yaml -f compose.http3.yaml exec app ruby bin/appctl setup-token` in a private local terminal. Enter the token in the form to [create the first administrator account](auth.md#first-time-setup).

## Verify and troubleshoot

Check that `curl --version` lists `HTTP3`. Adjust the origin below to match your installation. The commands use the copied CA certificate, so you can run these checks before adding it to the system trust store.

```sh
origin=https://localhost
curl --http3-only --cacert "$HOME/nvr-root.crt" -fsS -o /dev/null -w 'HTTP %{http_version} / %{response_code}\n' "$origin/"
curl --http2 --cacert "$HOME/nvr-root.crt" -fsS -o /dev/null -D - "$origin/"
curl --http1.1 --cacert "$HOME/nvr-root.crt" -fsS -o /dev/null -D - "$origin/"
```

The first command should report `HTTP 3 / 200`. Both TCP requests should return status 200 and an `Alt-Svc` header advertising `h3=":443"` or your chosen port. If QUIC fails, check UDP access, the certificate chain and the exact hostname. Docker uses `/ready` internally. Caddy returns 404 for that path on the public listener.

After editing the Caddyfile, recreate the proxy with `docker compose -f compose.yaml -f compose.http3.yaml up -d --force-recreate --no-deps caddy`. This disconnects existing clients.

The app accepts user requests only from the configured proxy IP. Caddy replaces `X-Real-IP` with the address of its immediate peer and removes incoming `Forwarded` headers. Rootless Docker or additional NAT may expose only the gateway IP to Caddy, so multiple devices can share the same IP limits. Verify the addresses recorded for two separate devices before adding IP exceptions. Use Caddy as the only reverse proxy in this configuration.

Caddy communicates with Ruby over HTTP/1.1. Requests to `/request` are limited to 65,536 bytes. Caddy buffers the complete request so Ruby receives an accurate `Content-Length` even if the QUIC client omitted it. This buffering applies only to incoming API requests. Responses and WebSocket upgrades pass through independently. When adding new public routes, update the path list in the Caddyfile.
