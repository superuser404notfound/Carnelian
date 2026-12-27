#!/usr/bin/env bash
# Starts a throwaway NetBird server with two peers on https://localhost:8443.
# Prints URL and TOKEN and writes them, with the owner login, to build/testserver/env.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
out="$(cd "$here/../.." && pwd)/build/testserver"

version=0.86.0
server=carnelian-nb
network=carnelian-nb-net
peers=(carnelian-peer-1 carnelian-peer-2)
url=https://localhost:8443
email=admin@example.com

die() {
  echo "up.sh: $*" >&2
  exit 1
}

# The token goes in through stdin so it does not show up in the process list.
api() {
  local method=$1 path=$2
  shift 2
  printf 'header = "Authorization: Token %s"\n' "$TOKEN" |
    curl -sS --fail-with-body --max-time 10 --cacert "$out/server.crt" -K - \
      -X "$method" -H 'Content-Type: application/json' "$@" "$url$path"
}

# docker start blocks for good while Docker Desktop waits on a macOS permission dialog.
start_container() {
  docker start "$1" >/dev/null &
  local pid=$! deadline=$((SECONDS + 60))
  while kill -0 "$pid" 2>/dev/null; do
    if ((SECONDS >= deadline)); then
      kill "$pid" 2>/dev/null || true
      die "docker start $1 hangs, look for an open permission dialog from Docker Desktop"
    fi
    sleep 1
  done
  wait "$pid" || die "could not start $1"
}

connected_peers() {
  api GET /api/peers 2>/dev/null | jq '[.[] | select(.connected)] | length' 2>/dev/null || echo 0
}

print_result() {
  echo "URL=$url"
  echo "TOKEN=$TOKEN"
}

for tool in docker openssl curl jq; do
  command -v "$tool" >/dev/null || die "$tool is missing"
done
docker info >/dev/null 2>&1 || die "Docker is not running"

# A healthy server is kept, so a second run does not throw away its state.
if [[ -f "$out/env" ]]; then
  # shellcheck disable=SC1091
  source "$out/env"
  if [[ "$(connected_peers)" == "${#peers[@]}" ]]; then
    print_result
    exit 0
  fi
fi

"$here/down.sh"
umask 077
# Files reach the containers with docker cp, not bind mounts: Docker Desktop needs
# a macOS permission for folders on external drives and hangs while it waits.
mkdir -p "$out/netbird/tls"

san="DNS:localhost,IP:127.0.0.1"
local_name="$(scutil --get LocalHostName 2>/dev/null || true)"
[[ -n "$local_name" ]] && san="$san,DNS:$local_name.local"
# Apple clients reject server certificates without serverAuth or valid for more than 825 days.
openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 397 \
  -subj "/CN=Carnelian test server" \
  -addext "subjectAltName=$san" \
  -addext "extendedKeyUsage=serverAuth" \
  -keyout "$out/netbird/tls/server.key" -out "$out/server.crt" 2>/dev/null ||
  die "openssl could not create the certificate"
cp "$out/server.crt" "$out/netbird/tls/server.crt"

sed -e "s|__AUTH_SECRET__|$(openssl rand -base64 32)|" \
  -e "s|__STORE_KEY__|$(openssl rand -base64 32)|" \
  "$here/config.yaml.tmpl" >"$out/netbird/config.yaml"

docker network create "$network" >/dev/null || die "could not create the network $network"
# Without NB_DISABLE_GEOLOCATION every fresh server downloads the GeoLite databases.
# The image has no data directory, the anonymous volume creates it. down.sh removes it.
docker create --name "$server" --network "$network" \
  -p 127.0.0.1:8443:443 \
  -e NB_SETUP_PAT_ENABLED=true \
  -e NB_DISABLE_GEOLOCATION=true \
  -v /var/lib/netbird \
  "netbirdio/netbird-server:$version" >/dev/null || die "could not create $server"
docker cp "$out/netbird" "$server:/etc/" || die "could not copy the config into $server"
start_container "$server"

SECONDS=0
until curl -sf --max-time 2 --cacert "$out/server.crt" "$url/api/instance" >/dev/null 2>&1; do
  ((SECONDS < 60)) || die "the server did not answer within 60 s, see: docker logs $server"
  sleep 1
done

password="Nb1-$(openssl rand -hex 16)"
setup="$(curl -sS --fail-with-body --max-time 30 --cacert "$out/server.crt" \
  -H 'Content-Type: application/json' \
  -d @- "$url/api/setup" <<JSON
{"email":"$email","password":"$password","name":"Test Admin","create_pat":true,"pat_expire_in":30}
JSON
)" || die "setup failed: $setup"
TOKEN="$(jq -r '.personal_access_token // empty' <<<"$setup")"
[[ -n "$TOKEN" ]] || die "setup returned no token"

cat >"$out/env" <<ENV
URL=$url
TOKEN=$TOKEN
EMAIL=$email
PASSWORD=$password
ENV

setup_key="$(api POST /api/setup-keys \
  -d '{"name":"testserver","type":"reusable","expires_in":86400,"auto_groups":[],"usage_limit":0}' |
  jq -r '.key // empty')" || die "could not create a setup key"
[[ -n "$setup_key" ]] || die "the server returned no setup key"

names=(peer-one peer-two)
for i in "${!peers[@]}"; do
  # The server announces itself as localhost:8443, so each client forwards that
  # port to the server container before it starts.
  NB_SETUP_KEY="$setup_key" docker create --name "${peers[$i]}" --hostname "${names[$i]}" \
    --network "$network" \
    -e NB_SETUP_KEY \
    -e NB_MANAGEMENT_URL="$url" \
    -e NB_USE_NETSTACK_MODE=true \
    -e SSL_CERT_FILE=/etc/ssl/carnelian.crt \
    --entrypoint sh \
    "netbirdio/netbird:$version" \
    -c "nc -lk -s 127.0.0.1 -p 8443 -e nc $server 443 & exec /usr/local/bin/netbird-entrypoint.sh" >/dev/null ||
    die "could not create ${peers[$i]}"
  docker cp "$out/server.crt" "${peers[$i]}:/etc/ssl/carnelian.crt" ||
    die "could not copy the certificate into ${peers[$i]}"
  start_container "${peers[$i]}"
done

SECONDS=0
until [[ "$(connected_peers)" == "${#peers[@]}" ]]; do
  ((SECONDS < 60)) || die "the peers did not connect within 60 s, see: docker logs ${peers[0]}"
  sleep 2
done

print_result
