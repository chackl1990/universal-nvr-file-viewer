# HTTPS and HTTP/3 on the private network

The default endpoint is **[https://10.0.0.10:3000/setup](https://10.0.0.10:3000/setup)**. A single container runs Caddy and Ruby under separate [Landlock profiles](landlock.md). Port 3000 accepts HTTP/3 over UDP and HTTP/2 or HTTP/1.1 over TCP. An HTTP request to the old setup URL receives a 308 redirect to HTTPS on the same port. Use the HTTPS URL directly when entering a setup token or signing in.

## Address and ports

The Docker host must own the address published by Compose. The defaults assume that this is `10.0.0.10`. Allow TCP **and** UDP on port 3000 only from the intended LAN or reverse proxies. Do not forward the service through an Internet router. Caddy advertises HTTP/3 via `Alt-Svc`. If UDP is blocked, browsers can continue over TCP.

To use another address, change `NVR_BIND` in the project’s `.env` file. Compose derives the installation link and local certificate name from the bind address and port. Set `NVR_ORIGIN` only if you want to override these defaults. For example, a LAN server with a DNS name could use the following settings.

```dotenv
NVR_BIND=192.168.10.20
NVR_PORT=3000
NVR_ORIGIN=https://camera.home.arpa:3000
```

The DNS name must resolve to the server or its reverse proxy. Use an HTTPS URL without a path. The browser port can differ from `NVR_PORT`, which controls the viewer's HTTPS listener. Port 3100 is reserved for Ruby on container loopback. For local testing, set `NVR_BIND=127.0.0.1` and use `https://127.0.0.1:3000`. Remove any stale `NVR_ORIGIN` first.

Caddy accepts all HTTP hostnames. It issues local certificates only for the configured address and `nvr.internal`. Direct clients must use an address covered by the certificate. An external proxy presents its own certificate to browsers. Restrict access to the listener with network rules and configure the intended public hostnames on the proxy.

Run `bash install.sh` for a new installation or `bash upgrade.sh` from an updated checkout for an existing installation. Both commands run from the directory containing [compose.yaml](../compose.yaml). Review the [installation instructions](../README.md) and [Landlock requirements](landlock.md) first. Caddy stores its local certificate authority and server certificates in `./data/tls` on the host, mounted at `/tls` in the container.

## Trust the local CA

With the bundled Caddy defaults, the server certificate is valid for 12 hours. Caddy renews it automatically. The intermediate certificate lasts seven days and the local root lasts about ten years. Trust the public root certificate so that routine server certificate renewals require no changes on the browser or reverse proxy. Preserve `./data/tls` during upgrades.

1. On the Docker host, copy **only the public root certificate** to a new file and check its fingerprint.

   ```sh
   docker compose exec -T app cat /tls/caddy/pki/authorities/local/root.crt > "$HOME/nvr-root.crt"
   openssl x509 -in "$HOME/nvr-root.crt" -noout -fingerprint -sha256
   ```

2. Transfer the certificate through a trusted channel, compare its fingerprint with the Docker host, and import it into the browser or operating system trust store of each intended client. This CA can issue certificates for other names too. Protect `./data/tls` and restrict access to the Docker daemon. Remove obsolete roots from clients when you rotate the CA.
3. Verify that the browser accepts the certificate without warnings. Open `/setup` from the LAN to [create the administrator](auth.md#first-time-setup). After setup use `/` to sign in.

## Trusted reverse proxies

Leave `NVR_TRUSTED_PROXIES` empty for direct access. Additional proxies must use HTTPS to Caddy, trust its CA and support [WebSocket upgrades](live.md). Preserve the browser's `Host` including any nonstandard port and pass `Origin` unchanged. The viewer compares these headers on each API request and WebSocket upgrade, and on streams when the browser supplies an origin. It ignores `X-Forwarded-Host`. Set the list to the **addresses of the proxies as seen by Caddy**, with commas between entries. Both individual addresses and CIDR ranges are supported.

```dotenv
NVR_TRUSTED_PROXIES=10.0.1.5,10.0.2.0/28,192.168.40.8/30,fd42:20::/64
```

- Trust only dedicated proxy addresses. A trusted peer can report the client's identity. Avoid trusting an entire client LAN, shared NAT gateway or Docker bridge. Keep container loopback out of the list because the local health check connects directly to Caddy without forwarding headers. The old singular `NVR_TRUSTED_PROXY` is accepted only when `NVR_TRUSTED_PROXIES` is unset. An explicitly empty list disables external proxy trust. Invalid values and all-address `/0` ranges prevent startup.
- Caddy overwrites the internal peer headers. Ruby ignores forwarded addresses from untrusted peers. For trusted peers, the app reads `X-Forwarded-For` from right to left, skips trusted hops and uses the first untrusted IP. If the chain is absent, it checks `X-Real-IP`. A malformed chain or one that provides no untrusted client fails closed with HTTP 403.
- The outermost trusted proxy must discard unverified client-supplied forwarding headers and set the real client IP. Subsequent proxies must append the verified peer. Check the addresses shown under **Sessions** from two devices before relying on IP rules. If container networking hides the client behind a private gateway, enforce access on the host firewall or a trusted upstream proxy.
- Setup requires a loopback, RFC 1918 IPv4 or IPv6 unique local address. The same check applies when submitting the encrypted setup request. The one-time token is always required. Once installed, the setup page is unavailable.

## YouShallNotPass

This example uses a viewer on `10.0.0.10`, a proxy connecting from `10.0.0.5` and a browser visiting `https://nvr.example.org/`. Replace the proxy IP and domain with your own. Use a dedicated hostname with the viewer at the site root.

1. In the viewer's `.env`, remove any `NVR_ORIGIN` line added for the proxy. Keep existing unrelated settings.

   ```dotenv
   NVR_BIND=10.0.0.10
   NVR_PORT=3000
   NVR_TRUSTED_PROXIES=10.0.0.5
   ```

2. From the updated project directory, run `bash upgrade.sh` for an existing installation or `bash install.sh` for a new one. Copy the viewer's **public** CA certificate, including the BEGIN and END lines.

   ```sh
   docker compose exec -T app cat /tls/caddy/pki/authorities/local/root.crt
   ```

3. Configure a proxy host in YouShallNotPass under **Hosts → General**. Give the public hostname a certificate trusted by your browser and enable **Force HTTPS**.

   | Setting | Value |
   | --- | --- |
   | Domains / Sources | `nvr.example.org` |
   | Upstream protocol | `https` |
   | Destination | `10.0.0.10` |
   | Forward port | `3000` |
   | Upstream HTTP version | `HTTP/1.1` |
   | WebSocket upgrade | On |
   | Verify HTTPS upstream certificate | On |
   | Expected certificate DNS name | `nvr.internal` |
   | Private upstream CA certificates (PEM) | Paste the viewer's public root certificate |
   | Proxy buffering and Cache assets | Off |

4. Open `https://nvr.example.org/`, sign in and check **Sessions** for the actual client IP. The direct LAN URL remains available with its own certificate and browser session. For first-time setup, connect from the private network.

The destination IP determines the connection. `nvr.internal` is the name for TLS verification and needs no DNS entry. Leave the browser hostname in the HTTP `Host` header. HTTP/1.1 enables WebSocket upgrades on this upstream connection. Browsers can still use HTTP/2 or HTTP/3 to the proxy. Forward the whole site, including `/live`, `/challenge`, `/request` and `/stream/*`. If the gateway returns 502, check the destination, port, upstream certificate name and CA. If the page loads but sign-in fails, check whether a custom header rule rewrites `Host` or `Origin`.

## Fix a 403 on both pages

When a PC connects directly to `https://10.0.0.10:3000`, its browser sends no forwarded client address. If the PC or a network containing it appears in the trusted proxy list, the server rejects the request before displaying either page. The bundled Caddy proxy needs no entry in this list.

For direct access, set `NVR_TRUSTED_PROXIES=` in `.env` and remove any legacy `NVR_TRUSTED_PROXY` setting. Check for shell or deployment overrides. On an installation already using `./data`, recreate the app from the project root and check the effective setting. If the previous version used Docker volumes, complete the migration first.

```sh
docker compose up -d --force-recreate --wait app
docker compose exec -T app printenv NVR_TRUSTED_PROXIES
```

The second command should print a blank line. A restart alone retains the old environment. Keep the existing installation and request a new setup token if needed. If you also use a separate reverse proxy, list only its addresses and verify that it sends the real client IP. A trusted proxy that omits the client address still receives 403 to protect private setup.

## Verification

Run the following checks after exporting the public CA. The first command needs a curl build with HTTP/3 support.

```sh
origin=https://10.0.0.10:3000
curl --http3-only --cacert "$HOME/nvr-root.crt" -fsS -o /dev/null -w 'HTTP %{http_version} / %{response_code}\n' "$origin/"
curl --http2 --cacert "$HOME/nvr-root.crt" -fsS -o /dev/null -D - "$origin/"
curl --http1.1 --cacert "$HOME/nvr-root.crt" -fsS -o /dev/null -D - "$origin/"
docker compose exec app ruby bin/healthcheck
```

Expect HTTP 200 on all three protocols. The TCP responses should advertise `h3=":3000"` or the port you selected. The container health check verifies the internal Ruby workers and makes a separate HTTPS request with certificate verification. Public requests to `/ready` receive HTTP 404. Caddy limits API requests to 65,536 bytes and passes them to Ruby over HTTP/1.1. Streaming responses and WebSocket upgrades remain unbuffered.

## Migrating from the two-container deployment

Stop the older two-container deployment using its original Compose files before replacing them. Retain the old volumes, `.env` and any existing `./data`. Update the source in place and review your port and proxy settings. The current [Caddyfile](../dockerbuild/Caddyfile) belongs to the single application image. Remove the old HTTP/3 override from your deployment command and clear any trusted proxy entry that referred to the old Caddy container.

Run `bash upgrade.sh`. With an empty host data directory, the upgrader copies the previous `nvrviewer_*` application volumes through read-only mounts and leaves the originals in place. It preserves the CA from `nvrviewer_tls` when available. The separate `caddy_data` volume from the older two-container deployment is outside this migration. If no TLS identity was migrated, Caddy creates a new local CA in `./data/tls`. Verify the fingerprint, replace obsolete client trust entries and check sign-in with an existing account. **Never initialize an existing installation again.**
