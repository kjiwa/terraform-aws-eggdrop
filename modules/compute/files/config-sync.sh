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

# No list exists until a probe has published one, so a failed read is silent.
sync_servers() {
  _servers_tmp="$(mktemp "$SERVERS.XXXXXX")"
  if ! aws s3 cp "s3://$1/bots/servers.json" "$_servers_tmp" --only-show-errors 2>/dev/null ||
    cmp -s "$_servers_tmp" "$SERVERS"; then
    rm -f "$_servers_tmp"
    return 0
  fi
  chown eggdrop "$_servers_tmp"
  mv "$_servers_tmp" "$SERVERS"
  log "server list changed"
}

sync_roster() {
  _main_bucket="$1"
  _main_tmp="$(mktemp "$SCRIPT_DIR/eggdrop.tcl.XXXXXX")"
  if ! aws s3 cp "s3://$_main_bucket/$KEY" "$_main_tmp" --only-show-errors; then
    rm -f "$_main_tmp"
    log "fetch failed; keeping the current roster"
    return 1
  fi
  if cmp -s "$_main_tmp" "$SCRIPT"; then
    rm -f "$_main_tmp"
    return 0
  fi
  chown eggdrop "$_main_tmp"
  mv "$_main_tmp" "$SCRIPT"
  log "roster changed"
  if systemctl is-active --quiet eggdrop.service; then
    systemctl reload eggdrop.service
    log "eggdrop reloaded"
  fi
}

main() {
  sync_servers "$1"
  sync_roster "$1"
}

main "$@"
