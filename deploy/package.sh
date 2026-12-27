#!/usr/bin/env bash
# Build the release files installed by install.sh and by the Updates page:
#   dist/nexpanel-linux-amd64.tar.gz, dist/SHA256SUMS, dist/install.sh
# Usage: VALKEY_BIN=/path/to/valkey-server deploy/package.sh 1.2.78
# Needs Erlang/OTP 27 + rebar3, Go (go.mod version), Node 20 + yarn. Build on Ubuntu 22.04 x86_64
# (the archive embeds the Erlang runtime, so it must be built on the oldest supported system).
set -euo pipefail
V="${1:?usage: deploy/package.sh X.Y.Z}"
[[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "the version must look like 1.2.78" >&2; exit 1; }
: "${VALKEY_BIN:?set VALKEY_BIN to a valkey-server binary}"
cd "$(dirname "$0")/.."
OUT=$PWD/dist
S=$OUT/stage/nexpanel
rm -rf "$OUT"
mkdir -p "$S/bin" "$S/db" "$S/deploy" "$OUT/panel"

echo "==> panel $V"
cp -a panel/rebar.config panel/rebar.lock panel/src panel/config "$OUT/panel/"
[ -d panel/include ] && cp -a panel/include "$OUT/panel/"
sed -i "s/{vsn, \"[^\"]*\"}/{vsn, \"$V\"}/" "$OUT/panel/src/nexpanel.app.src"
sed -i "s/{release, {nexpanel, \"[^\"]*\"}/{release, {nexpanel, \"$V\"}/" "$OUT/panel/rebar.config"
# the example module for developers (Modules page: install it or download its .zip)
mkdir -p "$OUT/panel/priv/examples" && cp -a examples/modules/notes "$OUT/panel/priv/examples/notes"
# the module market list shipped with the panel (used when the online list cannot be read)
cp -a market/modules.json "$OUT/panel/priv/market.json"
[ -f "$OUT/panel/priv/examples/notes/migrations/001_init.sql" ] && [ -f "$OUT/panel/priv/examples/notes/uninstall.sql" ] || { echo "example module: SQL files missing" >&2; exit 1; }
(cd "$OUT/panel" && rebar3 as default release)
cp -a "$OUT/panel/_build/default/rel/nexpanel" "$S/panel"

# NexPanel closed core (PROPRIETARY; its source is not in this repo). Ship the prebuilt native core (np_core.so)
# and its loader (np_core.beam). The panel serves no page and signs no stream without it (np_http -> np_core:stamp,
# tokens minted by the core). Built against the release OTP; must carry no debug/source chunks.
APP="$S/panel/lib/nexpanel-$V"
[ -f panel/core/np_core.so ] && [ -f panel/core/np_core.beam ] || { echo "closed core missing: panel/core/np_core.so + np_core.beam" >&2; exit 1; }
mkdir -p "$APP/priv"
install -m 644 panel/core/np_core.so "$APP/priv/np_core.so"
install -m 644 panel/core/np_core.beam "$APP/ebin/np_core.beam"
if grep -qa -e Dbgi -e Abst "$APP/ebin/np_core.beam"; then echo "np_core.beam carries source chunks (strip it)" >&2; exit 1; fi

# the engine keeps its own version (streamer/conns.go) and a build id = hash of its sources: an update whose engine
# sources did not change leaves the running engine alone (channels stay connected to their sources)
EV=$(sed -n 's/^var engineVersion = "\([0-9.]*\)"$/\1/p' streamer/conns.go)
[ -n "$EV" ] || { echo "engineVersion not found in streamer/conns.go" >&2; exit 1; }
EB=$(cd streamer && cat go.mod go.sum $(ls *.go | grep -v '_test\.go$' | LC_ALL=C sort) | sha256sum | cut -c1-16)
echo "==> streaming engine $EV (build $EB)"
(cd streamer && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -tags go264_nohwaccel -trimpath -buildvcs=false -ldflags "-s -w -X main.engineBuild=$EB" -o "$S/bin/nexstream" .)
echo "$EB" > "$S/bin/nexstream.build"
# the GPU transcoder (beta): the same engine allowed to load the NVIDIA / Intel driver libraries (dynamic, glibc);
# only its transcode worker is used, on servers with a GPU
(cd streamer && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -tags npgpu -trimpath -buildvcs=false -ldflags "-s -w -X main.engineBuild=$EB" -o "$S/bin/nexstream-gpu" .)

echo "==> web"
(cd web && yarn install --frozen-lockfile && yarn build)
cp -a web/dist "$S/web"
# the MAG portal pages (Ministra client, see ministra/NOTICE.md)
cp -a ministra "$S/ministra"

install -m 755 "$VALKEY_BIN" "$S/bin/valkey-server"
cp db/schema.sql "$S/db/"
cp deploy/np-cert.sh deploy/np-modpkg.sh deploy/importdb.sh deploy/nexpanel-update.sh deploy/nexpanel-reset-admin.sh deploy/nexpanel-action.sh deploy/ministra_profile.json deploy/ministra_lang.json "$S/deploy/"
chmod 755 "$S/deploy/"*.sh
echo "$V" > "$S/VERSION"
# licence and attribution terms, with the licences of the third-party code compiled into the engine
cp LICENSE NOTICE "$S/" 2>/dev/null || cp NOTICE "$S/"

tar czf "$OUT/nexpanel-linux-amd64.tar.gz" -C "$OUT/stage" nexpanel
install -m 755 install.sh "$OUT/install.sh"
(cd "$OUT" && sha256sum nexpanel-linux-amd64.tar.gz > SHA256SUMS)
rm -rf "$OUT/stage" "$OUT/panel"
ls -l "$OUT"
