#!/bin/sh
# Builds release/cf-remote-terminal-linux-x86_64.tar.gz in Docker (Debian 11), so
# that the program runs on any x86_64 Linux with glibc 2.31 or newer and libgmp.
# Two volumes keep later builds incremental.
set -eu
cd "$(dirname "$0")/.."
mkdir -p release
docker run --rm \
  -v "$PWD:/src:ro" -v "$PWD/release:/out" \
  -v cf-remote-terminal-release-cabal:/cabal -v cf-remote-terminal-release-build:/build \
  -e CABAL_DIR=/cabal -e OWNER="$(stat -c %u:%g .)" -e JOBS="${JOBS:-3}" -w /src \
  haskell:9.6.6-slim-bullseye sh -euc '
    [ -d /cabal/packages/hackage.haskell.org ] || (cd / && cabal update)
    options="--builddir=/build -j$JOBS"
    cabal build exe:cf-remote-terminal $options
    name=cf-remote-terminal
    rm -rf "/build/pack" && mkdir -p "/build/pack/$name"
    cp "$(cabal list-bin exe:cf-remote-terminal $options)" LICENSE worker.js config.example.json cf-remote-terminal.service "/build/pack/$name/"
    strip "/build/pack/$name/$name"
    "/build/pack/$name/$name" --version
    archive=$name-linux-x86_64.tar.gz
    tar -C /build/pack --owner=0 --group=0 -czf "/out/$archive" "$name"
    cd /out && sha256sum "$archive" > "$archive.sha256" && chown "$OWNER" "$archive" "$archive.sha256"'
ls -l release
