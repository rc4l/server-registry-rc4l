#!/usr/bin/env bash
# Deploy or upgrade this server registry.
#
#   curl -fsSL https://raw.githubusercontent.com/rc4l/server-registry-rc4l/main/deploy.sh | bash
#   curl -fsSL .../deploy.sh | bash -s -- 0.0.3      # pin a different version
#
# One curl line because a provider's browser console typically cannot paste newlines. Idempotent: re-run
# it to upgrade, and the ban lists survive. The container carries `restart: always`, so this is a
# ONE-TIME setup -- re-run only to change version.
set -euo pipefail

# No default. There used to be one, 0.0.3, and it went stale the first time anything shipped past
# it, so a hand-run deploy would quietly DOWNGRADE the registry. The rename made it worse: 0.0.3
# exists only under the old image name, so the fallback now names a tag that cannot be pulled at all.
# Refusing is the only answer that is right in both cases.
VERSION="${1:-}"
if [ -z "$VERSION" ]; then
	echo "!! no version given. Usage: deploy.sh <version>   e.g. deploy.sh 0.1.6, or an experimental 0.1.6.CROSSPLAY.0" >&2
	exit 2
fi
# An experimental image is named <stable>.<series>.<number>, as the engine repo's registry-image workflow counts them.
# Matched as one string: grep tests each line, so a version with a newline in it passed on its first line.
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(\.[A-Za-z][A-Za-z0-9-]*\.[0-9]+)?$ ]]; then
	echo "!! expected a version like 0.1.6 or 0.1.6.CROSSPLAY.0, got '${VERSION}'" >&2
	exit 2
fi

DIR="${SERVER_REGISTRY_DIR:-/srv/server-registry}"
PORT=15300
# The registry's DNS name. Given, Caddy takes a certificate for it and passes browser players'
# WebSocket (wss://<name>/) to the registry's TCP 15300; a browser cannot open a plain socket to it.
# Remembered in ${DIR}/registry-host, so a CI upgrade, which passes only a version, keeps Caddy.
HOST="${SERVER_REGISTRY_HOST:-}"

echo "==> ForkUnderA server registry ${VERSION} -> ${DIR}"

command -v docker >/dev/null || { echo "!! docker is not installed" >&2; exit 1; }
# Compose v2 is a docker subcommand; v1 was a separate binary. Support both rather than assume.
if docker compose version >/dev/null 2>&1; then COMPOSE="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then COMPOSE="docker-compose"
else echo "!! neither 'docker compose' nor 'docker-compose' found" >&2; exit 1; fi

# uid 1000 is the non-root `registry` user inside the image. Without this the daemon cannot write to
# its own volume -- and CI cannot catch it, because the smoke test runs with no mount.
mkdir -p "${DIR}/data"
chown -R 1000:1000 "${DIR}/data"

if [ -n "$HOST" ]; then
	if ! printf '%s' "$HOST" | grep -Eq '^[A-Za-z0-9.-]+$'; then
		echo "!! expected a DNS name in SERVER_REGISTRY_HOST, got '${HOST}'" >&2
		exit 2
	fi
	printf '%s\n' "$HOST" > "${DIR}/registry-host"
elif [ -f "${DIR}/registry-host" ]; then
	HOST="$(head -n1 "${DIR}/registry-host")"
fi

# Create the four IP lists empty. The daemon runs fine without them, but it logs four
# "could not open" warnings that read like errors -- and an operator cannot discover which files
# exist without reading engine source.
for f in banlist.txt whitelist.txt blocklist.txt multiserver_whitelist.txt; do
	[ -e "${DIR}/data/${f}" ] || install -o 1000 -g 1000 -m 644 /dev/null "${DIR}/data/${f}"
done

cat > "${DIR}/docker-compose.yml" <<EOF
services:
  server-registry:
    image: ghcr.io/rc4l/forkundera-server-registry:${VERSION}
    container_name: server-registry
    restart: always
    ports:
      - "${PORT}:${PORT}/udp"
    volumes:
      - ./data:/data
EOF

if [ -n "$HOST" ]; then
	mkdir -p "${DIR}/caddy"
	# The registry sees every browser arrive from Caddy, so Caddy writes the browser's own address into the
	# path. The registry believes it only from a private address like Caddy's, and limits each address's
	# sockets and joins by it, so one machine cannot take every browser slot. Caddy sees that address
	# because the network below carries IPv6; without it Docker hands every IPv6 visitor in as one address.
	cat > "${DIR}/Caddyfile" <<EOF
${HOST} {
	rewrite * /?from={remote_host}
	reverse_proxy server-registry:${PORT}
}
EOF
	cat >> "${DIR}/docker-compose.yml" <<EOF
  caddy:
    image: caddy:2
    container_name: server-registry-caddy
    restart: always
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./caddy:/data
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
EOF
fi

# The networks block goes last, after Caddy's service, so the service is not read as a network.
cat >> "${DIR}/docker-compose.yml" <<EOF

# [rc4l] IPv6 on the published port, and it has to be here rather than set by hand on the host --
# this file is rewritten on every deploy, so a manual edit is undone the next time anything ships.
#
# Without it Docker hands v6 to the userland proxy, which REWRITES THE SOURCE ADDRESS. The registry
# keys a server on the address its announce arrived from, so every IPv6 server would be recorded as
# one internal address: no v6 listing, no v6 verification, no v6 punch. It fails as silence rather
# than as an error, which is why it is worth a comment this long.
#
# Needs "ipv6": true and "ip6tables": true in /etc/docker/daemon.json on the host as well; the
# network cannot carry v6 if the daemon does not.
networks:
  default:
    enable_ipv6: true
    ipam:
      config:
        - subnet: fd00:fa:2::/64
EOF

# Keep the CI forced command in step with the repo, on hosts that use one.
#
# ci-deploy.sh is installed on the host rather than fetched per call, so without this, changing it
# meant someone re-running ci-authorize.sh by hand -- a manual step in the middle of a setup whose
# entire point was removing manual steps.
#
# This grants nothing new: deploy.sh is already fetched from the same repo and run as root, so anyone
# able to alter it could rewrite authorized_keys directly. The constraint on the deploy key was never
# stronger than "whoever controls this repo", and self-updating does not change that.
#
# Only ever an UPGRADE, never an install: if no forced command exists, this host has not authorised CI
# and should not silently acquire it. Written to a temp file and renamed, because this script may be
# running as a child of the very file being replaced -- rename swaps the inode and leaves the running
# process reading the old one, where `curl -o` onto the live path would truncate it mid-execution.
CI_WRAPPER="${DIR}/ci-deploy.sh"
if [ -f "$CI_WRAPPER" ]; then
	if curl -fsSL -H 'Cache-Control: no-cache' \
		"https://raw.githubusercontent.com/rc4l/server-registry-rc4l/main/ci-deploy.sh?t=$(date +%s)" \
		-o "${CI_WRAPPER}.new" 2>/dev/null; then
		chmod 750 "${CI_WRAPPER}.new"
		mv "${CI_WRAPPER}.new" "$CI_WRAPPER"
		echo "==> refreshed the CI forced command"
	else
		rm -f "${CI_WRAPPER}.new"
		echo "==> NOTE: could not refresh the CI forced command; keeping the installed one"
	fi
fi

# Best-effort: a host may use ufw, nftables, a cloud firewall, or nothing. Never fail the deploy over
# it, but say so -- a silently unreachable registry looks exactly like a broken one.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
	ufw allow "${PORT}/udp" >/dev/null 2>&1 && echo "==> ufw: opened ${PORT}/udp"
	if [ -n "$HOST" ]; then
		ufw allow 80/tcp >/dev/null 2>&1 && ufw allow 443/tcp >/dev/null 2>&1 && echo "==> ufw: opened 80/tcp and 443/tcp for Caddy"
	fi
else
	echo "==> NOTE: ufw not active. Ensure UDP ${PORT} is open (host firewall / provider firewall)"
	if [ -n "$HOST" ]; then echo "==> NOTE: and TCP 80 and 443, for Caddy's certificate and browser players"; fi
fi
if [ -z "$HOST" ]; then echo "==> NOTE: SERVER_REGISTRY_HOST is not set, so browser players cannot reach this registry"; fi

cd "${DIR}"
$COMPOSE pull
$COMPOSE up -d

echo "==> waiting for the daemon"
sleep 4

# The registry's log names every server and client that has talked to it -- IP addresses are the
# entire content of the interesting lines. That is fine on your own terminal and NOT fine when this
# script runs from CI, whose output is public: one deploy publishes the address of everyone connected
# at that moment.
#
# So print the log only when a human is watching, or when something has actually gone wrong, and mask
# addresses whenever stdout is not a terminal. Found the hard way -- the first automated deploy put a
# home IP into a public Actions log.
show_logs() {
	if [ -t 1 ]; then
		$COMPOSE logs --tail=20
	else
		$COMPOSE logs --tail=20 | sed -E 's/([0-9]{1,3}\.){3}[0-9]{1,3}/<ip>/g; s/([0-9A-Fa-f]{1,4}:){3,7}[0-9A-Fa-f]{1,4}|[0-9A-Fa-f:]*::[0-9A-Fa-f:]*/<ip>/g'
	fi
}

[ -t 1 ] && show_logs

# Assert it is up rather than leaving the operator to read logs: a container that starts and
# immediately dies still prints a banner.
if [ "$(docker inspect -f '{{.State.Running}}' server-registry 2>/dev/null)" != "true" ]; then
	echo "!! server-registry is NOT running:" >&2
	show_logs >&2
	exit 1
fi
if [ -n "$HOST" ] && [ "$(docker inspect -f '{{.State.Running}}' server-registry-caddy 2>/dev/null)" != "true" ]; then
	echo "!! server-registry-caddy is NOT running:" >&2
	$COMPOSE logs --tail=20 caddy >&2
	exit 1
fi
echo "==> OK: running on UDP ${PORT}"
if [ -n "$HOST" ]; then echo "==> OK: browser players reach it at wss://${HOST}/"; fi
