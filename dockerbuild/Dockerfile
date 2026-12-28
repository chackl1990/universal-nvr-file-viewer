FROM debian:trixie-slim AS base
ENV DEBIAN_FRONTEND=noninteractive

FROM base AS build
RUN --mount=type=secret,id=ca,mode=0444 \
    --mount=type=bind,source=app/lib/landlock.c,target=/src/landlock.c \
    --mount=type=bind,source=app/lib/storage/reader.c,target=/src/reader.c \
    if [ -f /run/secrets/ca ]; then \
      sed -i 's|http://deb|https://deb|g' /etc/apt/sources.list.d/debian.sources; \
      echo 'Acquire::https::CaInfo "/run/secrets/ca";' > /etc/apt/apt.conf.d/99ca; \
    fi && apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev libnfs-dev libsmbclient-dev && \
    cc -std=c11 -O2 -Wall -I/usr/include/samba-4.0 -o /reader /src/reader.c -lsmbclient -lnfs && \
    cc -std=c11 -O2 -Wall -Wextra -o /landlock /src/landlock.c

FROM base AS runtime
ENV LANG=C.UTF-8 MALLOC_ARENA_MAX=2
WORKDIR /app
# Optional BuildKit CA bundle for networks with an HTTPS inspection proxy.
RUN --mount=type=secret,id=ca,mode=0444 \
    if [ -f /run/secrets/ca ]; then \
      sed -i 's|http://deb|https://deb|g' /etc/apt/sources.list.d/debian.sources; \
      echo 'Acquire::https::CaInfo "/run/secrets/ca";' > /etc/apt/apt.conf.d/99ca; \
    fi && apt-get update && apt-get install -y --no-install-recommends \
      ruby puma ruby-rack ruby-tzinfo ruby-rotp ruby-rbnacl ruby-websocket-driver ruby-minitest \
      libargon2-1 ffmpeg libnfs14 libsmbclient0 tzdata curl && \
    rm -rf /var/lib/apt/lists/* /etc/apt/apt.conf.d/99ca && \
    groupadd -g 10001 viewer && useradd --no-create-home -u 10001 -g viewer -d /tmp viewer && \
    install -d -o viewer -g viewer -m 700 /data /data/state /data/cams /data/logs /config /keys /backups
ENV HOME=/tmp PATH="/app/bin:${PATH}"

FROM scratch AS source
COPY app/lib /lib
COPY app/public /public
# ZIP extractors and non-Unix filesystems may discard executable bits.
COPY --chmod=0755 app/bin /bin
COPY dockerbuild/prepare-data.rb /bin/prepare-data
COPY --from=build /reader /lib/storage/reader
COPY --from=build /landlock /bin/landlock
COPY LICENSE docs/TweetNaCl.LICENSE /

FROM runtime AS test
ENV NVR_LANDLOCK=auto
COPY --from=source / /app
COPY app/test test
CMD ["ruby","-Ilib:test","-e","Dir['test/*_test.rb'].sort.each { |f| require_relative f }"]

FROM runtime
COPY --from=source --chmod=u=rwX,go=rX / /app
USER 10001:10001
EXPOSE 3000/tcp
CMD ["/app/bin/landlock","web","/usr/bin/ruby","/app/bin/server"]
