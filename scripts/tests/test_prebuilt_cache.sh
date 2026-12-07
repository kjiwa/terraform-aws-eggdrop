#!/bin/sh
# Tests for the prebuilt-binary cache in modules/compute/files/user_data.sh.tftpl:
# cache hit, cache miss (bundle + upload), corrupt-cache fallback, and the
# boot order both paths share.
set -eu

TESTS_DIR="$(
  unset CDPATH
  cd -- "$(dirname -- "$0")" && pwd
)"
readonly TESTS_DIR
readonly USER_DATA_TPL="$TESTS_DIR/../../modules/compute/files/user_data.sh.tftpl"
# shellcheck source=lib.sh
. "$TESTS_DIR/lib.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/eggdrop-cache-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/s3"
readonly AWS_LOG="$WORK/aws.log"
readonly RPM_LOG="$WORK/rpm.log"
readonly DNF_LOG="$WORK/dnf.log"
readonly RENDERED="$WORK/user_data.sh"
export AWS_LOG RPM_LOG DNF_LOG WORK

# Render template placeholders to concrete test values.
# shellcheck disable=SC2016
sed \
  -e 's/\${region}/us-west-2/g' \
  -e 's/\${bucket}/test-bucket/g' \
  -e 's/\${eggdrop_version}/1.10.2/g' \
  -e 's/\${eggdrop_sha256}/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef/g' \
  -e 's/\${log_group}/\/eggdrop\/irc/g' \
  -e 's/\${asg_name}/eggdrop/g' \
  -e 's/\${nicks}/bot1,bot2/g' \
  -e 's/\${config_hash}/deadbeef/g' \
  -e 's/\$\${/{/g' \
  -e 's/%{ if ident }//g' \
  -e 's/%{ endif }//g' \
  "$USER_DATA_TPL" >"$RENDERED"
# Fix $${...} -> ${...} produced by sed above.
sed -i.bak 's/{EGGDROP_/$\{EGGDROP_/g' "$RENDERED"
rm -f "$RENDERED.bak"

if command -v shellcheck >/dev/null 2>&1; then
  assert_status "rendered user_data passes shellcheck" 0 shellcheck -s sh "$RENDERED"
fi
assert_status "rendered user_data passes sh -n" 0 sh -n "$RENDERED"

cat >"$WORK/bin/aws" <<'STUB'
#!/bin/sh
echo "$*" >>"$AWS_LOG"
case "$1 $2" in
  "s3api head-object")
    key=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--key" ]; then key="$2"; shift 2; continue; fi
      shift
    done
    [ -f "$WORK/s3/$key" ]
    ;;
  "s3 cp")
    src="$3"
    dst="$4"
    case "$src" in
      s3://*)
        key="${src#s3://*/}"
        [ -f "$WORK/s3/$key" ] || exit 1
        cp "$WORK/s3/$key" "$dst"
        ;;
      *)
        key="${dst#s3://*/}"
        mkdir -p "$WORK/s3/$(dirname "$key")"
        cp "$src" "$WORK/s3/$key"
        ;;
    esac
    ;;
  *) exit 0 ;;
esac
STUB

cat >"$WORK/bin/rpm" <<'STUB'
#!/bin/sh
echo "$*" >>"$RPM_LOG"
STUB

cat >"$WORK/bin/dnf" <<'STUB'
#!/bin/sh
echo "$*" >>"$DNF_LOG"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --downloaddir) destdir="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "${destdir:-}" ]; then
  printf 'fake-rpm\n' >"$destdir/tcl-8.6.rpm"
fi
STUB

cat >"$WORK/bin/id" <<'STUB'
#!/bin/sh
exit 0
STUB

cat >"$WORK/bin/chown" <<'STUB'
#!/bin/sh
exit 0
STUB

chmod +x "$WORK/bin/"*
PATH="$WORK/bin:$PATH"
export PATH

EGGDROP_HOME_DIR="$WORK/opt/eggdrop"
EGGDROP_BUILD_DIR="$WORK/build"
EGGDROP_CACHE_DIR="$WORK/cache"
EGGDROP_USER_DATA_LOG="$WORK/user-data.log"
EGGDROP_RETRY_SLEEP_SECONDS=0
EGGDROP_FSTAB="$WORK/fstab"
EGGDROP_USER_DATA_SOURCED=1
export EGGDROP_HOME_DIR EGGDROP_BUILD_DIR EGGDROP_CACHE_DIR EGGDROP_USER_DATA_LOG EGGDROP_RETRY_SLEEP_SECONDS EGGDROP_USER_DATA_SOURCED EGGDROP_FSTAB

# shellcheck source=/dev/null
. "$RENDERED"

IMAGE_ID="ami-0123456789abcdef0"
ARCH="$(uname -m)"
EXPECTED_KEY="builds/eggdrop-1.10.2-0123456789ab-${IMAGE_ID}-${ARCH}.tar.gz"
assert_eq "cache_key format" "$EXPECTED_KEY" "$(cache_key)"

# 1. Cache miss -> save_prebuilt_cache bundles and uploads.
: >"$AWS_LOG"
: >"$DNF_LOG"
assert_status "cache miss returns 1" 1 try_prebuilt_cache
mkdir -p "$EGGDROP_HOME_DIR"
printf '#!/bin/sh\necho eggdrop\n' >"$EGGDROP_HOME_DIR/eggdrop"
chmod +x "$EGGDROP_HOME_DIR/eggdrop"
save_prebuilt_cache
assert_eq "cache bundle uploaded to S3" "yes" "$([ -f "$WORK/s3/$EXPECTED_KEY" ] && echo yes || echo no)"
assert_eq "dnf downloaded tcl" "yes" "$(grep -q 'reinstall -y --downloadonly --downloaddir .* tcl' "$DNF_LOG" && echo yes || echo no)"

# 2. Cache hit -> installs rpm and eggdrop binary.
rm -rf "$EGGDROP_HOME_DIR"
: >"$RPM_LOG"
assert_status "cache hit returns 0" 0 try_prebuilt_cache
assert_eq "eggdrop binary restored" "yes" "$([ -x "$EGGDROP_HOME_DIR/eggdrop" ] && echo yes || echo no)"
assert_eq "rpm installed bundled tcl" "yes" "$(grep -q 'tcl-8.6.rpm' "$RPM_LOG" && echo yes || echo no)"

# 3. Corrupt cache -> falls back cleanly (returns 1, cleans cache dir).
printf 'not-a-gzip-tarball' >"$WORK/s3/$EXPECTED_KEY"
assert_status "corrupt cache returns 1" 1 try_prebuilt_cache
assert_eq "cache dir cleaned after corrupt tarball" "no" "$([ -d "$EGGDROP_CACHE_DIR" ] && echo yes || echo no)"

# 4. Swap survives a reboot.
# shellcheck disable=SC2329 # enable_swap invokes the stubs
(
  fallocate() { :; }
  make_swap() { :; }
  enable_swap
) >/dev/null 2>&1
assert_eq "swap file is listed in fstab" "/swapfile none swap sw 0 0" "$(cat "$EGGDROP_FSTAB" 2>/dev/null)"

# 5. Every boot path has swap before the bot starts.
readonly BOOT_LOG="$WORK/boot.log"
# shellcheck disable=SC2329 # main invokes the stubs
boot_steps() {
  _boot_steps_hit="$1"
  : >"$BOOT_LOG"
  (
    enable_swap() { echo swap >>"$BOOT_LOG"; }
    install_build_tools() { :; }
    fetch_tarball() { :; }
    build_eggdrop() { :; }
    save_prebuilt_cache() { :; }
    fetch_config() { :; }
    create_log_stream() { :; }
    write_units() { :; }
    enable_security_updates() { :; }
    fetch_imds() { echo stub; }
    try_prebuilt_cache() { return "$_boot_steps_hit"; }
    systemctl() { [ "$1" != "enable" ] || echo start >>"$BOOT_LOG"; }
    main
  ) >/dev/null 2>&1
  tr '\n' ' ' <"$BOOT_LOG"
}
assert_eq "cache hit boot enables swap, then starts" "swap start " "$(boot_steps 0)"
assert_eq "cache miss boot enables swap, then starts" "swap start " "$(boot_steps 1)"

finish
