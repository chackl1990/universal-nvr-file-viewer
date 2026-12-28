#!/usr/bin/env bash
# Upgrade an existing viewer using the files in this checkout.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
exec bash dockerbuild/deploy.sh upgrade "$@"
