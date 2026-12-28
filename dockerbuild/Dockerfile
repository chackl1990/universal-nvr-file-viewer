FROM debian:trixie-slim AS base
ENV DEBIAN_FRONTEND=noninteractive
# Optional BuildKit CA bundle for networks with an HTTPS inspection proxy.
RUN --mount=type=secret,id=ca,mode=0444 \
    if [ -f /run/secrets/ca ]; then \
      sed -i 's|http://deb|https://deb|g' /etc/apt/sources.list.d/debian.sources; \
      echo 'Acquire::https::CaInfo "/run/secrets/ca";' > /etc/apt/apt.conf.d/99ca; \
    fi && apt-get update && apt-get install -y --no-install-recommends \
      ruby ruby-webrick ruby-tzinfo ruby-rotp ruby-rbnacl libargon2-1 ffmpeg \
      libnfs14 libsmbclient0 tzdata ca-certificates && \
    rm -rf /var/lib/apt/lists/* /etc/apt/apt.conf.d/99ca
WORKDIR /app

FROM base AS build
RUN --mount=type=secret,id=ca,mode=0444 \
    if [ -f /run/secrets/ca ]; then echo 'Acquire::https::CaInfo "/run/secrets/ca";' > /etc/apt/apt.conf.d/99ca; fi && \
    apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev libnfs-dev libsmbclient-dev ruby-minitest
COPY app/lib/storage/reader.c lib/storage/
RUN cc -std=c11 -O2 -Wall -I/usr/include/samba-4.0 -o lib/storage/reader lib/storage/reader.c -lsmbclient -lnfs

RUN --mount=type=bind,source=app/lib/landlock.c,target=/src/landlock.c \
    cc -std=c11 -O2 -Wall -Wextra -o /landlock /src/landlock.c

FROM caddy:2-alpine AS caddy

FROM base AS runtime
ENV LANG=C.UTF-8
RUN --mount=type=secret,id=ca,mode=0444 \
    --mount=from=build,source=/app/lib/storage/reader,target=/tmp/reader \
    --mount=from=caddy,source=/usr/bin/caddy,target=/tmp/caddy \
    if [ -f /run/secrets/ca ]; then echo 'Acquire::https::CaInfo "/run/secrets/ca";' > /etc/apt/apt.conf.d/99ca; fi && \
    apt-get update && apt-get install -y --no-install-recommends ruby-websocket-driver ruby-minitest curl && \
    rm -rf /var/lib/apt/lists/* /etc/apt/apt.conf.d/99ca && \
    install -D -m 755 /tmp/reader /app/lib/storage/reader && install -m 755 /tmp/caddy /usr/bin/caddy && \
    groupadd -g 10001 viewer && useradd --no-create-home -u 10001 -g viewer -d /tmp viewer && \
    install -d -o viewer -g viewer -m 700 /data /data/state /data/cams /data/logs /config /keys /backups /tls
ENV HOME=/tmp PATH="/app/bin:${PATH}"

FROM scratch AS source
COPY app/lib /lib
COPY app/public /public
# ZIP extractors and non-Unix filesystems may discard executable bits.
COPY --chmod=0755 app/bin /bin
COPY dockerbuild/prepare-data.rb /bin/prepare-data
COPY --from=build /landlock /bin/landlock
COPY LICENSE docs/TweetNaCl.LICENSE dockerbuild/Caddyfile /

FROM runtime AS test
ENV NVR_LANDLOCK=auto
COPY --from=source / /app
COPY app/test test
CMD ["ruby","-Ilib:test","-e","Dir['test/*_test.rb'].sort.each { |f| require_relative f }"]

FROM runtime
COPY --from=source --chmod=u=rwX,go=rX / /app
USER 10001:10001
EXPOSE 3000/tcp 3000/udp
CMD ["ruby","--disable-gems","bin/start"]
