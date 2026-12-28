#!/usr/bin/env bash
# Initialize a new viewer from this checkout.
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
exec bash dockerbuild/deploy.sh install "$@"
