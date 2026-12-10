#!/usr/bin/env bash
# Isolated tests for reset_silverstripe_web_cache and cleanup_silverstripe_web_cache_staging.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "silverstripe-cache: $1" >&2
  if [[ -n "${2:-}" ]]; then
    printf '%s\n' "$2" >&2
  fi
  exit 1
}

app="${tmp}/app"
mkdir -p "$app"
export SITEHOST_APP_PATH="$app"

unset SITEHOST_LIB_LOADED
# shellcheck source=../actions/ssh/lib.sh
source "${root}/actions/ssh/lib.sh"

cache="${app}/silverstripe-cache"

cache_mode() {
  python3 -c 'import os,sys; print(format(os.stat(sys.argv[1]).st_mode & 0o777, "o"))' "$1"
}

assert_no_staging_dirs() {
  shopt -s nullglob
  local left=( "${app}"/silverstripe-cache.old.* "${app}"/silverstripe-cache.new.* )
  shopt -u nullglob
  ((${#left[@]} == 0)) || fail "expected no staging directories" "$(printf '%s\n' "${left[@]}")"
}

run_reset_and_cleanup() {
  reset_silverstripe_web_cache
  cleanup_silverstripe_web_cache_staging
}

# 1. Live cache with files, custom mode, and .htaccess → empty live dir, mode preserved.
rm -rf "$cache"
mkdir -p "$cache"
chmod 0750 "$cache"
printf 'seed\n' > "${cache}/compiled.php"
printf '%s\n' 'Require all denied' > "${cache}/.htaccess"
run_reset_and_cleanup
[[ -d "$cache" && -f "${cache}/.htaccess" ]] || fail "live cache should keep .htaccess only"
[[ ! -e "${cache}/compiled.php" ]] || fail "live cache should not keep old files"
grep -q 'Require all denied' "${cache}/.htaccess" || fail ".htaccess content should be preserved"
mode="$(cache_mode "$cache")"
[[ "$mode" == "750" ]] || fail "live cache mode should be preserved" "$mode"
assert_no_staging_dirs

# 2. Missing live directory → 0777 and default .htaccess.
rm -rf "$cache"
unset SILVERSTRIPE_CACHE_SWAP_ID
run_reset_and_cleanup
[[ -d "$cache" && -f "${cache}/.htaccess" ]] || fail "missing live should create cache dir and .htaccess"
mode="$(cache_mode "$cache")"
[[ "$mode" == "777" ]] || fail "missing live should use mode 777" "$mode"
grep -q 'Require all denied' "${cache}/.htaccess" || fail "missing live should write Require all denied"
assert_no_staging_dirs

# 3. rm stub that fails on basename silverstripe-cache: swap still succeeds (no rm on live name).
rm -rf "$cache"
bin3="${tmp}/bin3"
mkdir -p "$bin3"
cat > "${bin3}/rm" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
  [[ "$arg" == -* ]] && continue
  if [[ "$(basename "$arg")" == silverstripe-cache ]]; then
    echo "rm: cannot remove '$arg': Directory not empty" >&2
    exit 1
  fi
done
exec /bin/rm "$@"
STUB
chmod +x "${bin3}/rm"
mkdir -p "$cache"
printf 'x\n' > "${cache}/.htaccess"
set +e
PATH="${bin3}:${PATH}" run_reset_and_cleanup
status=$?
set -e
[[ "$status" -eq 0 ]] || fail "reset+cleanup must succeed when rm rejects the live cache name"
assert_no_staging_dirs

# 4. rm stub fails only on silverstripe-cache.old.* → warning, exit 0.
rm -rf "$cache"
bin4="${tmp}/bin4"
mkdir -p "$bin4"
cat > "${bin4}/rm" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
  [[ "$arg" == -* ]] && continue
  base="$(basename "$arg")"
  case "$base" in
    silverstripe-cache.old.*)
      echo "rm: cannot remove '$arg': Directory not empty" >&2
      exit 1
      ;;
  esac
done
exec /bin/rm "$@"
STUB
chmod +x "${bin4}/rm"
mkdir -p "$cache"
printf '%s\n' 'Require all denied' > "${cache}/.htaccess"
set +e
out="$(
  PATH="${bin4}:${PATH}" bash -c '
    source "'"${root}"'/actions/ssh/lib.sh"
    export SITEHOST_APP_PATH="'"$app"'"
    reset_silverstripe_web_cache
    cleanup_silverstripe_web_cache_staging
  ' 2>&1
)"
status=$?
set -e
[[ "$status" -eq 0 ]] || fail "cleanup should not fail deploy on old-dir rm errors" "$out"
[[ "$out" == *"::warning title=Silverstripe cache cleanup::"* ]] || fail "should warn when old staging rm fails" "$out"
[[ -d "$cache" && -f "${cache}/.htaccess" ]] || fail "live cache should remain after cleanup warning"

# 5. Stale .old.* / .new.* from older runs removed; live cache replaced cleanly.
rm -rf "$cache" "${app}"/silverstripe-cache.old.* "${app}"/silverstripe-cache.new.*
mkdir -p "${app}/silverstripe-cache.old.stale-run" "${app}/silverstripe-cache.new.stale-run"
printf 'stale\n' > "${app}/silverstripe-cache.old.stale-run/x"
printf 'stale\n' > "${app}/silverstripe-cache.new.stale-run/x"
mkdir -p "$cache"
printf 'live\n' > "${cache}/warm.php"
printf '%s\n' 'Require all denied' > "${cache}/.htaccess"
run_reset_and_cleanup
[[ ! -d "${app}/silverstripe-cache.old.stale-run" ]] || fail "stale old.* staging should be removed"
[[ ! -d "${app}/silverstripe-cache.new.stale-run" ]] || fail "stale new.* staging should be removed"
[[ -d "$cache" && -f "${cache}/.htaccess" && ! -e "${cache}/warm.php" ]] || fail "live cache should be fresh"
assert_no_staging_dirs

echo "silverstripe cache test passed"