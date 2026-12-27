#!/usr/bin/env bash
# Removes what up.sh created. Everything is named explicitly, other containers stay.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"

die() {
  echo "down.sh: $*" >&2
  exit 1
}

docker info >/dev/null 2>&1 || die "Docker is not running"

for name in carnelian-peer-1 carnelian-peer-2 carnelian-nb; do
  if docker container inspect "$name" >/dev/null 2>&1; then
    docker rm -f -v "$name" >/dev/null
  fi
done

if docker network inspect carnelian-nb-net >/dev/null 2>&1; then
  docker network rm carnelian-nb-net >/dev/null
fi

rm -rf "$root/build/testserver"
