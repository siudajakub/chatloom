#!/usr/bin/env bash
# Install, roll back or remove the remote MCP on the Beeper host. Run as root.
#
#   install.sh install OWNER PUBLIC_URL   OWNER is the account that runs Beeper Server
#   install.sh trust                      let the passkeys added so far approve messages
#   install.sh rollback                   back to the previous release
#   install.sh uninstall                  stop and remove; keeps /var/lib and /etc data
#
# It never touches Beeper Server, bridges, the worker or nginx. Nothing is
# public until you add the nginx site yourself.
set -euo pipefail
R=${CHATLOOM_ROOT:-}            # a scratch folder in tests
APP=$R/opt/chatloom-mcp
UNITS=$R/etc/systemd/system
CONF=$R/etc/chatloom-mcp/config.json
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC=$(dirname "$HERE")
ctl() { if [ -n "$R" ]; then echo "systemctl $*"; else systemctl "$@"; fi; }
die() { echo "install.sh: $*" >&2; exit 1; }
[ -n "$R" ] || [ "$(id -u)" = 0 ] || die "run as root"

switch() { ln -sfn "$1" "$APP/current.new" && mv -T "$APP/current.new" "$APP/current"; }
restart() { ctl daemon-reload; ctl enable chatloom-mcp-gateway chatloom-mcp-remote; ctl restart chatloom-mcp-gateway chatloom-mcp-remote; }

case ${1:-} in
install)
  owner=${2:?OWNER}; url=${3:?PUBLIC_URL}
  [[ $url =~ ^https://[a-z0-9.-]+$ ]] || die "PUBLIC_URL must look like https://mcp.example.com"
  id "$owner" >/dev/null || die "no such account: $owner"
  python3 -I -c 'import sys, cryptography; assert sys.version_info >= (3, 10)' || die "needs Python 3.10+ and python3-cryptography"
  if [ -z "$R" ] && ! id chatloom-mcp >/dev/null 2>&1; then
    useradd --system --home-dir /nonexistent --no-create-home --shell /usr/sbin/nologin chatloom-mcp
  fi
  uid=$(id -u chatloom-mcp 2>/dev/null || { [ -n "$R" ] && echo 990; })
  id=$(cd "$SRC" && sha256sum server.py gateway.py remote/*.py remote/static/* | sha256sum | cut -c1-12)
  release=$APP/releases/$id
  if [ ! -d "$release" ]; then
    install -d -m 755 "$release.tmp/remote/static"
    (cd "$SRC" && for f in server.py gateway.py remote/*.py remote/static/*; do install -m 644 "$f" "$release.tmp/$f"; done)
    mv "$release.tmp" "$release"
  fi
  if [ -L "$APP/current" ] && [ "$(readlink "$APP/current")" != "releases/$id" ]; then
    readlink "$APP/current" > "$APP/previous"
  fi
  switch "releases/$id"
  install -d -m 755 "$UNITS" "$(dirname "$CONF")"
  sed "s/@OWNER@/$owner/; s/@OWNER_GROUP@/$(id -gn "$owner")/; s/@UID@/$uid/" "$HERE/chatloom-mcp-gateway.service" > "$UNITS/chatloom-mcp-gateway.service"
  install -m 644 "$HERE/chatloom-mcp-remote.service" "$UNITS/chatloom-mcp-remote.service"
  if [ ! -e "$CONF" ]; then
    sed "s#https://mcp.example.com#$url#" "$HERE/config.example.json" > "$CONF"
    chmod 644 "$CONF"           # no secrets in it
  fi
  restart
  echo "installed release $id; config: $CONF"
  ;;
trust)
  # The gateway keeps its own copy, so the public service cannot add a key that sends.
  unit=$UNITS/chatloom-mcp-gateway.service
  owner=$(sed -n 's/^User=//p' "$unit") || die "install first"
  keys=$(runuser -u chatloom-mcp -- python3 -I "$APP/current/remote/app.py" --config "$CONF" trusted-keys)
  runuser -u chatloom-mcp -- python3 -I "$APP/current/remote/app.py" --config "$CONF" status | grep '^passkey' || die "no passkey yet"
  read -r -p "Are these all yours? They will be able to approve messages. [y/N] " yes
  [ "$yes" = y ] || die "nothing changed"
  state=$R/var/lib/chatloom-mcp-gateway
  printf '%s\n' "$keys" | install -m 600 -o "$owner" /dev/stdin "$state/passkeys.json"
  echo "trusted. Run this again after you add or remove a passkey."
  ;;
rollback)
  [ -s "$APP/previous" ] || die "no previous release"
  now=$(readlink "$APP/current")
  switch "$(cat "$APP/previous")"
  echo "$now" > "$APP/previous"
  restart
  echo "now running $(readlink "$APP/current")"
  ;;
uninstall)
  ctl disable --now chatloom-mcp-remote chatloom-mcp-gateway
  rm -f "$UNITS/chatloom-mcp-remote.service" "$UNITS/chatloom-mcp-gateway.service"
  ctl daemon-reload
  echo "removed the services; kept $APP, $CONF and /var/lib/chatloom-mcp"
  ;;
*) die "usage: install.sh install OWNER PUBLIC_URL | trust | rollback | uninstall" ;;
esac
