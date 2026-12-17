#!/bin/zsh
# Rebuilds MediaRemoteAdapter.framework + MediaRemoteAdapterTestClient from ./source
# (ungive/mediaremote-adapter @ 9e9dcbe, BSD-3-Clause, see LICENSE). Needs cmake.
set -euo pipefail
cd "$(dirname "$0")"
B=$(mktemp -d)
cmake -S source -B "$B" -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$B" >/dev/null
rm -rf MediaRemoteAdapter.framework MediaRemoteAdapterTestClient
cp -R "$B/MediaRemoteAdapter.framework" .
cp "$B/MediaRemoteAdapterTestClient" .
rm -rf "$B"
echo "Rebuilt MediaRemoteAdapter.framework"
