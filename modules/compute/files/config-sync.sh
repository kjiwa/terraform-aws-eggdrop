#!/bin/sh
# Applies a changed roster (config/eggdrop.tcl) from the bot bucket: replaces
# the live script and reloads the running bot, which rehashes without
# dropping its IRC connection. Also keeps the server list the bots share
# (bots/servers.json) current; the bot reads it without a reload.
# Usage: config-sync.sh BUCKET
set -eu

readonly SCRIPT_DIR="${EGGDROP_SCRIPTS_DIR:-/opt/eggdrop/scripts}"
readonly SCRIPT="$SCRIPT_DIR/eggdrop.tcl"
readonly KEY="config/eggdrop.tcl"
SERVERS="$(dirname -- "$SCRIPT_DIR")/servers.json"
readonly SERVERS

log() {
  echo "[config-sync] $*"
}

# The destinations are in directories the bot owns, so they are written as the
# bot: root following a path the bot can replace with a symlink would hand it
# any file on the system.
install_as_bot() {
  # shellcheck disable=SC2016 # expanded by the inner sh
  runuser -u eggdrop -- sh -c 'cat >"$1.new" && mv "$1.new" "$1"' sh "$2" <"$1"
}

# No list exists until a probe has published one, so a failed read is silent.
sync_servers() {
  if ! aws s3 cp "s3://$1/bots/servers.json" "$2" --only-show-errors 2>/dev/null ||
    cmp -s "$2" "$SERVERS"; then
    return 0
  fi
  install_as_bot "$2" "$SERVERS"
  log "server list changed"
}

sync_roster() {
  if ! aws s3 cp "s3://$1/$KEY" "$2" --only-show-errors; then
    log "fetch failed; keeping the current roster"
    return 1
  fi
  if cmp -s "$2" "$SCRIPT"; then
    return 0
  fi
  install_as_bot "$2" "$SCRIPT"
  log "roster changed"
  if systemctl is-active --quiet eggdrop.service; then
    systemctl reload eggdrop.service
    log "eggdrop reloaded"
  fi
}

main() {
  _main_staging="$(mktemp -d "${TMPDIR:-/tmp}/config-sync.XXXXXX")"
  trap 'rm -rf "$_main_staging"' EXIT
  sync_servers "$1" "$_main_staging/servers.json"
  sync_roster "$1" "$_main_staging/eggdrop.tcl"
}

main "$@"
