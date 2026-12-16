#!/bin/sh
# Tests for modules/compute/files/config-sync.sh: the live roster is replaced
# and the bot reloaded only when the bucket copy differs. aws, systemctl and
# chown are stubs.
set -eu

TESTS_DIR="$(
  unset CDPATH
  cd -- "$(dirname -- "$0")" && pwd
)"
readonly TESTS_DIR
readonly SYNC="$TESTS_DIR/../../modules/compute/files/config-sync.sh"
# shellcheck source=lib.sh
. "$TESTS_DIR/lib.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/eggdrop-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/scripts"
readonly SYSTEMCTL_LOG="$WORK/systemctl.log"
readonly REMOTE="$WORK/remote.tcl"
readonly LIVE="$WORK/scripts/eggdrop.tcl"
readonly REMOTE_SERVERS="$WORK/remote-servers.json"
readonly LIVE_SERVERS="$WORK/servers.json"
readonly RUNUSER_LOG="$WORK/runuser.log"
export SYSTEMCTL_LOG REMOTE REMOTE_SERVERS RUNUSER_LOG
export EGGDROP_SCRIPTS_DIR="$WORK/scripts"

# The stub aws copies REMOTE to the destination, or fails when AWS_FAIL is set.
cat >"$WORK/bin/aws" <<'STUB'
#!/bin/sh
[ -z "${AWS_FAIL:-}" ] || exit 1
case "$3" in
*/bots/servers.json) cp "$REMOTE_SERVERS" "$4" 2>/dev/null ;;
*) cp "$REMOTE" "$4" ;;
esac
STUB
cat >"$WORK/bin/systemctl" <<'STUB'
#!/bin/sh
echo "$*" >>"$SYSTEMCTL_LOG"
[ "$1" != is-active ] || [ -z "${INACTIVE:-}" ]
STUB
cat >"$WORK/bin/runuser" <<'STUB'
#!/bin/sh
echo "$2" >>"$RUNUSER_LOG"
shift 3
exec "$@"
STUB
cat >"$WORK/bin/chown" <<'STUB'
#!/bin/sh
echo "chown must not run: the target directory belongs to the bot" >&2
exit 1
STUB
chmod +x "$WORK/bin/"*
PATH="$WORK/bin:$PATH"
export PATH

reset() {
  printf 'old' >"$LIVE"
  printf 'new' >"$REMOTE"
  : >"$SYSTEMCTL_LOG"
  : >"$RUNUSER_LOG"
  rm -f "$REMOTE_SERVERS" "$LIVE_SERVERS"
  unset AWS_FAIL INACTIVE
}

reset
printf 'old' >"$REMOTE"
assert_status "unchanged exits 0" 0 sh "$SYNC" b
assert_eq "unchanged does not reload" "no" "$(grep -q '^reload' "$SYSTEMCTL_LOG" && echo yes || echo no)"
assert_eq "unchanged leaves no temp file" "1" "$(find "$WORK/scripts" -type f | wc -l | tr -d ' ')"
assert_eq "unchanged keeps the file" "old" "$(cat "$LIVE")"

reset
assert_status "changed exits 0" 0 sh "$SYNC" b
assert_eq "changed replaces the file" "new" "$(cat "$LIVE")"
assert_eq "changed is written as the bot user" "eggdrop" "$(cat "$RUNUSER_LOG")"
assert_eq "changed reloads" "yes" "$(grep -q '^reload eggdrop.service' "$SYSTEMCTL_LOG" && echo yes || echo no)"
assert_eq "changed leaves no temp file" "1" "$(find "$WORK/scripts" -type f | wc -l | tr -d ' ')"

reset
INACTIVE=1
export INACTIVE
assert_status "inactive exits 0" 0 sh "$SYNC" b
assert_eq "inactive replaces the file" "new" "$(cat "$LIVE")"
assert_eq "inactive does not reload" "no" "$(grep -q '^reload' "$SYSTEMCTL_LOG" && echo yes || echo no)"

reset
AWS_FAIL=1
export AWS_FAIL
assert_status "aws failure exits non-zero" 1 sh "$SYNC" b
assert_eq "aws failure keeps the file" "old" "$(cat "$LIVE")"
assert_eq "aws failure does not reload" "no" "$(grep -q '^reload' "$SYSTEMCTL_LOG" && echo yes || echo no)"
assert_eq "aws failure leaves no temp file" "1" "$(find "$WORK/scripts" -type f | wc -l | tr -d ' ')"

reset
printf 'old' >"$REMOTE"
printf 'list' >"$REMOTE_SERVERS"
assert_status "new server list exits 0" 0 sh "$SYNC" b
assert_eq "new server list is installed" "list" "$(cat "$LIVE_SERVERS")"
assert_eq "new server list is written as the bot user" "eggdrop" "$(cat "$RUNUSER_LOG")"
assert_eq "new server list does not reload" "no" "$(grep -q '^reload' "$SYSTEMCTL_LOG" && echo yes || echo no)"

reset
printf 'old' >"$REMOTE"
printf 'kept' >"$LIVE_SERVERS"
assert_status "no published list exits 0" 0 sh "$SYNC" b
assert_eq "no published list keeps the local one" "kept" "$(cat "$LIVE_SERVERS")"
assert_eq "no published list leaves no temp file" "1" "$(find "$WORK" -maxdepth 1 -name 'servers.json*' | wc -l | tr -d ' ')"

finish
