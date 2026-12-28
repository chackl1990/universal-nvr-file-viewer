#!/usr/bin/env bash
# Called from the project root by install.sh and upgrade.sh.
set -euo pipefail
umask 077

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ $# == 1 && ( $1 == install || $1 == upgrade ) ]] || fail 'Run install.sh or upgrade.sh without arguments.'
action=$1
command -v flock >/dev/null || fail 'Install flock (util-linux) first.'
exec 9< .
flock -n 9 || fail 'Another deployment is running.'
[[ ! -L data && ! -L .env ]] || fail 'Use a local data directory and a regular .env file.'
[[ ! -e data || -d data ]] || fail 'The data path must be a directory.'
[[ ! -e .env || -f .env ]] || fail 'The .env path must be a regular file.'

compose=(docker compose -f compose.yaml)
maintenance=("${compose[@]}" -f dockerbuild/compose.maintenance.yaml)
"${maintenance[@]}" config --quiet
image=$("${compose[@]}" config --images)
existing=$("${compose[@]}" ps --all --quiet app)
if [[ $action == install && -n $existing ]]; then
    fail 'A viewer container already exists. Use upgrade.sh.'
fi

if [[ $action == install && ! -e .env ]]; then
    cp .env.example .env
    echo 'Created .env with LAN defaults. Edit it if your host address differs.'
fi

# Build and validate the new version before interrupting the current viewer.
build=(docker build -f dockerbuild/Dockerfile -t "$image")
if [[ -n ${NVR_BUILD_CA:-} ]]; then
    build+=(--secret "id=ca,src=$NVR_BUILD_CA")
fi
"${build[@]}" .
offline=(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges)
# Let Compose resolve .env and shell overrides. Never evaluate .env as shell code.
settings=$("${compose[@]}" config --format json | "${offline[@]}" -i "$image" ruby -rjson -e '
  require_relative "lib/client_ip"
  require_relative "lib/endpoint"
  config = JSON.parse(STDIN.read)
  env = config.fetch("services").fetch("app").fetch("environment")
  NVR::ClientIP.new(env)
  endpoint = NVR::Endpoint.new(env)
  ENV["NVR_LANDLOCK"] = env.fetch("NVR_LANDLOCK")
  exit 1 unless system("/app/bin/landlock", "web", "/usr/bin/ruby", "-e", "exit 0")
  puts [config.fetch("name"), endpoint.origin].join(" ")
')
read -r project origin <<<"$settings"
[[ -n $project && -n $origin ]] || fail 'Could not resolve the Compose project and HTTPS endpoint.'

mode=$action
legacy=()
volumes=$(docker volume ls --format '{{.Name}}')
for name in data config keys tls backups; do
    volume="${project}_$name"
    if grep -Fxq -- "$volume" <<<"$volumes"; then
        [[ $action != install ]] || fail "Found $volume. Use upgrade.sh for an existing installation."
        legacy+=(--mount "type=volume,source=$volume,target=/legacy/$name,readonly")
    fi
done

if [[ $action == upgrade && ! -e data/state ]]; then
    for name in data config keys; do
        volume="${project}_$name"
        grep -Fxq -- "$volume" <<<"$volumes" || fail "No existing ./data/state or complete legacy installation for $project."
    done
    mode=migrate
fi
if [[ -n $existing ]]; then
    # Do not stop a different checkout with the same Compose project name.
    source=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data/state"}}{{.Source}}{{else if eq .Destination "/data"}}{{.Name}}{{end}}{{end}}' "$existing")
    if [[ $mode == migrate ]]; then
        [[ $source == "${project}_data" ]] || fail 'Container does not use the expected legacy volume. Check the project and data path.'
    else
        [[ $source == "$(pwd -P)/data/state" ]] || fail 'The existing viewer uses another data path. Check the project directory.'
    fi
fi
# Never change permissions on a populated directory that may belong to another application.
mkdir -p data
first_entry=$(find data -mindepth 1 -maxdepth 1 -print -quit)
if [[ -z $first_entry ]]; then
    chmod 0700 data
elif [[ $mode == migrate ]]; then
    fail 'Migration requires an empty ./data directory. Preserve any previous copies separately.'
fi
prepare=("${offline[@]}" --user 0:0 --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER
         --mount "type=bind,source=$(pwd -P)/data,target=/target")
if [[ $mode == migrate ]]; then
    echo 'Migrating from read-only Docker volumes to ./data. The original volumes will be retained.'
    prepare+=("${legacy[@]}")
fi

# Until Compose replaces the old container, a failed check can safely restart it.
restart_id=
on_exit() {
    if [[ -n $restart_id ]]; then
        echo 'Deployment interrupted. Restarting the previous container.' >&2
        docker start "$restart_id" >&2 || echo 'Check docker compose ps --all and docker compose logs app.' >&2
    fi
}
trap on_exit EXIT
if [[ -n $existing && $(docker inspect -f '{{.State.Running}}' "$existing") == true ]]; then
    restart_id=$existing
    "${compose[@]}" stop app
fi
"${prepare[@]}" "$image" ruby /app/bin/prepare-data "$mode"
chmod 0700 data
if [[ $action == install ]]; then
    operation=init
else
    operation=backup
fi
"${maintenance[@]}" run --rm --no-deps -T app ruby bin/maintenance "$operation"
restart_id=
"${compose[@]}" up -d --no-build --wait --wait-timeout 180 app ||
    fail 'Startup failed. Check .env and docker compose logs app. Keep ./data and retry with upgrade.sh.'
printf 'Viewer ready at %s/\n' "$origin"
printf 'If setup is pending, open %s/setup and run this command in a private terminal.\n' "$origin"
echo '  docker compose exec app ruby /app/bin/appctl setup-token'
