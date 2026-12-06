#!/bin/sh
# Deploys a published release on this Docker Compose host: first install, upgrade or rollback.
set -eu

usage() {
  cat <<'EOF'
Usage: deploy/docker-deploy.sh RELEASE_ID [--email ADDRESS] [--wait-timeout SECONDS] [--change-host]

Deploys GitHub Release RELEASE_ID of pmh2612/Hold-til-Dawn: checks out the server commit the
release pins, pulls the images, starts the stack drained (or drains it and waits for live
matches), sets GAME_HOST and HTD_IMAGE in .env, recreates the stack and runs the release check.
Admissions stay drained until you run deploy/docker-ops.sh off.

  --email ADDRESS         Let's Encrypt email, needed only to issue a missing certificate
                          (default: $CERTBOT_EMAIL)
  --wait-timeout SECONDS  How long to wait for live matches to end (default 3600)
  --change-host           Accept a lobby host different from GAME_HOST in .env

For a local rehearsal set COMPOSE_PROFILES=local and COMPOSE_FILE=compose.yaml:compose.local.yaml.
EOF
}

die() { echo "docker-deploy: $*" >&2; exit 1; }
say() { echo "docker-deploy: $*" >&2; }

# Prints the lowercased lobby host of a RELEASE manifest ($1) if it belongs to release $2.
manifest_host() {
  [ "$(grep -c '^release=' "$1" || true)" = 1 ] && grep -Fqx "release=$2" "$1" || return 1
  [ "$(grep -c '^lobby=' "$1" || true)" = 1 ] || return 1
  host=$(sed -n 's|^lobby=wss://||p' "$1")
  printf '%s\n' "$host" | grep -Eqx '([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,63}' || return 1
  printf '%s\n' "$host" | tr '[:upper:]' '[:lower:]'
}

# Prints the commit of a GitHub contents API response ($1) for a submodule.
submodule_commit() {
  fields=$(tr '{},' '[\n*]' < "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*:[[:space:]]*/:/; s/[[:space:]]*$//')
  printf '%s\n' "$fields" | grep -qx '"type":"submodule"' || return 1
  sha=$(printf '%s\n' "$fields" | sed -n 's/^"sha":"\([0-9a-f]\{40\}\)"$/\1/p')
  case $sha in *[!0-9a-f]*|'') return 1 ;; esac
  printf '%s\n' "$sha"
}

# Run from a temporary copy: checking out another server commit may change or remove this file.
if [ -z "${HTD_DEPLOY_COPY:-}" ]; then
  HTD_DEPLOY_ROOT=$(cd "$(dirname "$0")/.." && pwd)
  HTD_DEPLOY_COPY=$(mktemp "${TMPDIR:-/tmp}/docker-deploy.XXXXXX")
  cp "$0" "$HTD_DEPLOY_COPY"
  export HTD_DEPLOY_ROOT HTD_DEPLOY_COPY
  exec sh "$HTD_DEPLOY_COPY" "$@"
fi
rm -f "$HTD_DEPLOY_COPY"
cd "$HTD_DEPLOY_ROOT"
root=$HTD_DEPLOY_ROOT
unset HTD_DEPLOY_ROOT HTD_DEPLOY_COPY
export LC_ALL=C

release='' email=${CERTBOT_EMAIL:-} wait_timeout=3600 change_host=''
while [ $# -gt 0 ]; do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --email) [ $# -ge 2 ] || die '--email needs an address.'; email=$2; shift ;;
    --wait-timeout) [ $# -ge 2 ] || die '--wait-timeout needs seconds.'; wait_timeout=$2; shift ;;
    --change-host) change_host=1 ;;
    -*) usage >&2; exit 2 ;;
    *) [ -z "$release" ] || { usage >&2; exit 2; }; release=$1 ;;
  esac
  shift
done
[ -n "$release" ] || { usage >&2; exit 2; }
case $release in [!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) die "Invalid release ID: $release" ;; esac
[ ${#release} -le 128 ] || die 'Release IDs have at most 128 characters.'
case $wait_timeout in ''|*[!0-9]*|0?*) die '--wait-timeout needs a whole number of seconds.' ;; esac
repo=pmh2612/Hold-til-Dawn

export COMPOSE_PROFILES="${COMPOSE_PROFILES:-production}"
case $COMPOSE_PROFILES in
  production)
    case ${COMPOSE_FILE:-}:${COMPOSE_PROJECT_NAME:-} in
      *compose.local.yaml*|*:hold-til-dawn-local) die 'COMPOSE_FILE or COMPOSE_PROJECT_NAME is left from a local rehearsal; unset it.' ;;
    esac ;;
  local)
    export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-hold-til-dawn-local}"
    export COMPOSE_FILE="${COMPOSE_FILE:-compose.yaml:compose.local.yaml}" ;;
  *) die 'COMPOSE_PROFILES must be production or local.' ;;
esac
for tool in curl git docker; do
  command -v "$tool" >/dev/null || die "$tool is required."
done
docker compose version >/dev/null 2>&1 || die 'The Docker Compose plugin is required.'

# Until the stack is recreated, a failure restores the previous checkout and leaves .env alone.
restore='' prev=''
work=$(mktemp -d "${TMPDIR:-/tmp}/docker-deploy.XXXXXX")
trap 'rm -rf "$work"; if [ -n "$restore" ] && git checkout --quiet "$prev"; then say "Restored the checkout to $prev; .env and the running containers are unchanged."; fi' EXIT
trap 'exit 1' HUP INT TERM
curl -fsSL --retry 3 -o "$work/RELEASE" "https://github.com/$repo/releases/download/$release/RELEASE" ||
  die "Release $release of $repo was not found or has no RELEASE asset."
host=$(manifest_host "$work/RELEASE" "$release") ||
  die "The RELEASE asset of $release lacks a single matching release= line and a valid lobby=wss:// line."
curl -fsS --retry 3 -H 'Accept: application/vnd.github+json' -o "$work/server.json" \
  "https://api.github.com/repos/$repo/contents/multiplayer-server?ref=refs/tags/$release" ||
  die "Could not read the server commit pinned by tag $release."
commit=$(submodule_commit "$work/server.json") || die "Tag $release does not pin multiplayer-server to a commit."
image=ghcr.io/pmh2612/hold-til-dawn:$release
say "Release $release: lobby wss://$host, image $image, server commit $commit."

if [ -n "${GAME_HOST+x}${HTD_IMAGE+x}" ]; then
  say 'Ignoring GAME_HOST and HTD_IMAGE from the shell. They override .env, so unset them before running docker compose by hand.'
fi
if [ "$COMPOSE_PROFILES" = production ]; then
  export GAME_HOST="$host"
  current=$(if [ -f .env ]; then sed -n 's/^GAME_HOST=//p' .env | tail -n 1 | tr -d "\"' "; fi)
  if [ -n "$current" ] && [ "$current" != "$host" ] && [ -z "$change_host" ]; then
    die "Release $release serves $host but .env has GAME_HOST=$current. Pass --change-host to switch hosts."
  fi
else
  export GAME_HOST=127.0.0.1
fi
export HTD_IMAGE="$image"

[ -z "$(git status --porcelain --untracked-files=no)" ] ||
  die 'Tracked files in this checkout are modified. Commit or discard them first.'
git fetch --quiet origin
if ! git cat-file -e "$commit^{commit}" 2>/dev/null; then
  git fetch --quiet origin "$commit" || die "Server commit $commit is not in origin."
fi
if ! git cat-file -e "$commit:compose.yaml" 2>/dev/null || ! git cat-file -e "$commit:deploy/docker-ops.sh" 2>/dev/null; then
  die "Server commit $commit has no Docker Compose deployment."
fi
prev=$(git symbolic-ref -q --short HEAD || git rev-parse HEAD)
restore=1
say "Checking out server commit $commit."
git checkout --quiet --detach "$commit"

key=${WORKER_KEY:-./worker.key}
if [ ! -e "$key" ]; then
  command -v openssl >/dev/null || die 'openssl is required to create the worker key.'
  (umask 077; openssl rand -hex 32 > "$key")
fi

say 'Pulling images.'
docker compose pull

if [ "$COMPOSE_PROFILES" = production ] &&
  ! docker compose run --rm --no-deps --entrypoint test certbot -s "/etc/letsencrypt/live/$host/fullchain.pem"; then
  [ -n "$email" ] || die "No certificate for $host yet. With DNS pointing at this host, pass --email ADDRESS to issue one."
  say "Issuing a certificate for $host."
  nginx=$(docker compose ps -q --status running nginx) || die 'Could not inspect the nginx container.'
  if [ -z "$nginx" ]; then COMPOSE_PROFILES=bootstrap docker compose up -d bootstrap; fi
  issued=1
  docker compose run --rm --no-deps --entrypoint certbot certbot certonly --non-interactive \
    --webroot -w /var/www/letsencrypt -d "$host" --email "$email" --agree-tos --no-eff-email || issued=
  if [ -z "$nginx" ]; then COMPOSE_PROFILES=bootstrap docker compose stop bootstrap; fi
  [ -n "$issued" ] || die "Certbot could not issue a certificate for $host. Check DNS and that TCP 80 reaches this host."
fi

running=$(docker compose ps -q --status running directory) || die 'Could not inspect the directory container.'
if [ -n "$running" ]; then
  say "Draining; waiting up to $wait_timeout seconds for live matches to end."
  deploy/docker-ops.sh on
  deploy/docker-ops.sh wait "$wait_timeout" ||
    die 'Live matches did not end in time. Admissions stay drained. Run this command again to keep waiting, or reopen with deploy/docker-ops.sh off.'
else
  say 'Seeding the drain flag for the first start.'
  docker compose run --rm --no-deps --user root --entrypoint sh init \
    -c 'mkdir -p /state; touch /state/drain; chown 1000:1000 /state /state/drain; chmod 700 /state; chmod 600 /state/drain'
fi

if [ "$COMPOSE_PROFILES" = production ]; then
  COMPOSE_PROFILES=bootstrap docker compose stop bootstrap
  restore=''
  [ -f .env ] || : > .env
  cp -p .env .env.deploy
  awk -v host="$host" -v image="$image" '
    /^GAME_HOST=/ { if (!h++) print "GAME_HOST=" host; next }
    /^HTD_IMAGE=/ { if (!i++) print "HTD_IMAGE=" image; next }
    { print }
    END { if (!h) print "GAME_HOST=" host; if (!i) print "HTD_IMAGE=" image }' .env > .env.deploy
  mv .env.deploy .env
fi
restore=''
say 'Recreating the stack.'
docker compose up -d --wait --force-recreate || die 'The stack did not become ready. Admissions stay drained; inspect docker compose logs.'
deploy/docker-ops.sh check || die 'The release check failed. Admissions stay drained; inspect docker compose logs directory.'

open=deploy/docker-ops.sh
if [ "$COMPOSE_PROFILES" = local ]; then
  open="COMPOSE_FILE=$COMPOSE_FILE COMPOSE_PROFILES=local COMPOSE_PROJECT_NAME=$COMPOSE_PROJECT_NAME $open"
fi
cat <<EOF
Release $release is running with admissions drained.
Clients: https://github.com/$repo/releases/tag/$release
Image: $image
Server commit: $commit
Open admissions, then create and join a room from these clients on an external network before
distributing them. If that fails, drain again with "$open on" and deploy the previous release.
  cd $root && $open off
EOF
