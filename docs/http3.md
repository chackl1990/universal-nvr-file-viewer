# HTTPS and HTTP/3 on the private network

The default endpoint is **[https://10.0.0.10:3000/setup](https://10.0.0.10:3000/setup)**. A single container runs Caddy and Ruby under separate [Landlock profiles](landlock.md). Port 3000 accepts HTTP/3 over UDP and HTTP/2 or HTTP/1.1 over TCP. An HTTP request to the old setup URL receives a 308 redirect to HTTPS on the same port. Use the HTTPS URL directly when entering a setup token or signing in.

## Address and ports

The Docker host must own the address published by Compose. The defaults assume that this is `10.0.0.10`. Allow TCP **and** UDP on port 3000 only from the intended LAN or reverse proxies. Do not forward the service through an Internet router. Caddy advertises HTTP/3 via `Alt-Svc`. If UDP is blocked, browsers can continue over TCP.

To use another address, change `NVR_BIND` in the project’s `.env` file. Compose derives the HTTPS origin from the bind address and port unless you explicitly set `NVR_ORIGIN`. For example, a LAN server with a DNS name could use the following settings.

```dotenv
NVR_BIND=192.168.10.20
NVR_PORT=3000
NVR_ORIGIN=https://camera.home.arpa:3000
```

The DNS name must resolve to the server or its reverse proxy. Use one HTTPS origin without a path. The browser port must agree with `NVR_PORT`. Port 3100 is reserved for Ruby on container loopback. Only Caddy faces the LAN. For local testing, set `NVR_BIND=127.0.0.1` and use `https://127.0.0.1:3000`. Remove any stale `NVR_ORIGIN` first.

Follow the [quick start](../README.md#quick-start-on-the-lan) for a new installation. For an existing installation, rebuild with `docker compose up -d --build app` after reviewing your address and Landlock settings. Caddy creates a local certificate authority and issues and renews the server certificate. The private key stays in the `tls` volume.

## Trust the local CA

1. On the Docker host, copy **only the public root certificate** to a new file and check its fingerprint.

   ```sh
   docker compose exec -T app cat /tls/caddy/pki/authorities/local/root.crt > "$HOME/nvr-root.crt"
   openssl x509 -in "$HOME/nvr-root.crt" -noout -fingerprint -sha256
   ```

2. Transfer the certificate through a trusted channel, compare its fingerprint with the Docker host, and import it into the browser or operating system trust store of each intended client. This CA can issue certificates for other names too. Protect the volume and restrict access to the Docker daemon. Remove obsolete roots from clients when you rotate the CA.
3. Verify that the browser accepts the certificate without warnings. Open `/setup` from the LAN to [create the administrator](auth.md#first-time-setup). After setup use `/` to sign in.

## Trusted reverse proxies

Leave `NVR_TRUSTED_PROXIES` empty for direct access. Additional proxies must use HTTPS to Caddy, trust its CA, preserve the configured host and browser origin, and support [WebSocket upgrades](live.md). Set the list to the **addresses of the proxies as seen by Caddy**, with commas between entries. Both individual addresses and CIDR ranges are supported.

```dotenv
NVR_TRUSTED_PROXIES=10.0.1.5,10.0.2.0/28,192.168.40.8/30,fd42:20::/64
```

- Trust only dedicated proxy addresses. A trusted peer can report the client's identity. Avoid trusting an entire client LAN, shared NAT gateway or Docker bridge. Keep container loopback out of the list because the local health check connects directly to Caddy without forwarding headers. The old singular `NVR_TRUSTED_PROXY` is accepted only when `NVR_TRUSTED_PROXIES` is unset. An explicitly empty list disables external proxy trust. Invalid values and all-address `/0` ranges prevent startup.
- Caddy overwrites the internal peer headers. Ruby ignores forwarded addresses from untrusted peers. For trusted peers, the app reads `X-Forwarded-For` from right to left, skips trusted hops and uses the first untrusted IP. If the chain is absent, it checks `X-Real-IP`. A malformed chain or one that provides no untrusted client fails closed with HTTP 403.
- The outermost trusted proxy must discard unverified client-supplied forwarding headers and set the real client IP. Subsequent proxies must append the verified peer. Check the addresses shown under **Sessions** from two devices before relying on IP rules. If container networking hides the client behind a private gateway, enforce access on the host firewall or a trusted upstream proxy.
- Setup requires a loopback, RFC 1918 IPv4 or IPv6 unique local address. The same check applies when submitting the encrypted setup request. The one-time token is always required. Once installed, the setup page is unavailable.

## Fix a 403 on both pages

When a PC connects directly to `https://10.0.0.10:3000`, its browser sends no forwarded client address. If the PC or a network containing it appears in the trusted proxy list, the server rejects the request before displaying either page. The bundled Caddy proxy needs no entry in this list.

For direct access, set `NVR_TRUSTED_PROXIES=` in `.env` and remove any legacy `NVR_TRUSTED_PROXY` setting. Check for shell or deployment overrides. From the Compose project directory, recreate the app with its existing volumes and check the effective setting.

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

Before updating, stop the old deployment using its existing Compose files. Preserve all volumes and keep the same Compose project name. The new `compose.yaml` replaces the optional HTTP/3 override. Remove obsolete port and proxy settings, including the previous Caddy container's trusted IP. The app reuses the data, configuration and key volumes. **Do not run initialization again.**

The new `tls` volume creates a fresh local CA. The old `caddy_data` volume is left untouched. Distribute and verify the new root as described above, then remove the obsolete trust entry on the clients. The original NAS shares remain read-only.
