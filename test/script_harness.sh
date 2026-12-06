#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
BASE="${SCRIPT_TEST_BASE:-${HOME:-/tmp}/.komari-zig-script-tests.$$}"
PASS=0
FAIL=0

cleanup() {
  if [ -n "${TEST_SERVICES:-}" ]; then
    for svc in $TEST_SERVICES; do
      rm -f "/etc/systemd/system/${svc}.service"
    done
  fi
  if [ "${SCRIPT_TEST_KEEP:-0}" != 1 ]; then
    rm -rf "$BASE"
  fi
}
trap cleanup EXIT HUP INT TERM

ok() {
  PASS=$((PASS + 1))
  printf 'ok - %s\n' "$1"
}

not_ok() {
  FAIL=$((FAIL + 1))
  printf 'not ok - %s\n' "$1" >&2
}

assert_file_contains() {
  file="$1"
  text="$2"
  grep -F -- "$text" "$file" >/dev/null 2>&1
}

assert_file_not_contains() {
  file="$1"
  text="$2"
  ! grep -F -- "$text" "$file" >/dev/null 2>&1
}

setup_case() {
  CASE="$BASE/$1"
  FAKEBIN="$CASE/bin"
  INSTALL_DIR="$CASE/install"
  FIXTURES="$CASE/fixtures"
  LOG="$CASE/calls.log"
  SERVICE="komari-script-test-$1"
  ASSET="${2:-komari-agent-linux-amd64}"
  mkdir -p "$FAKEBIN" "$INSTALL_DIR" "$FIXTURES"
  : > "$LOG"
  TEST_SERVICES="${TEST_SERVICES:-} $SERVICE"
  write_good_asset "$FIXTURES/$ASSET"
  sha256sum "$FIXTURES/$ASSET" | awk -v name="$ASSET" '{print $1 "  " name}' > "$FIXTURES/SHA256SUMS"
  write_fakes
}

write_good_asset() {
  file="$1"
  cat > "$file" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--show-warning" ]; then exit 0; fi
printf 'komari test agent\n'
exit 0
EOF
  chmod 0755 "$file"
}

write_bad_preflight_asset() {
  file="$1"
  cat > "$file" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "--show-warning" ]; then
  printf 'preflight stdout\n'
  printf '%s\n' "${SCRIPT_TEST_PREFLIGHT_ERROR:-preflight stderr}" 'second stderr line' >&2
  exit "${SCRIPT_TEST_PREFLIGHT_RC:-9}"
fi
exit 0
EOF
  chmod 0755 "$file"
  sha256sum "$file" | awk -v name="$ASSET" '{print $1 "  " name}' > "$FIXTURES/SHA256SUMS"
}

write_fake_elf_header() {
  printf '\177ELF%b%b' "\\00$2" "\\00$3" > "$1"
}

write_bad_checksum() {
  printf '%064d  %s\n' 0 "$ASSET" > "$FIXTURES/SHA256SUMS"
}

write_fakes() {
  cat > "$FAKEBIN/curl" <<'EOF'
#!/bin/sh
out=""
fmt=""
url=""
orig_args="$*"
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -w) fmt="$2"; shift 2 ;;
    --connect-timeout|--max-time) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf 'curl-args %s\n' "$orig_args" >> "$SCRIPT_TEST_LOG"
printf 'curl %s\n' "$url" >> "$SCRIPT_TEST_LOG"
case "$out:$fmt" in
  /dev/null:*) printf '0.010'; exit 0 ;;
esac
case "$url" in
  *SHA256SUMS) is_sums=1 ;;
  *) is_sums=0 ;;
esac
case "$url" in
  https://github.com/*) is_direct=1 ;;
  *) is_direct=0 ;;
esac
if [ "${SCRIPT_TEST_DIRECT_BINARY_FAIL:-0}" = 1 ] && [ "$is_direct" = 1 ] && [ "$is_sums" = 0 ]; then
  exit 22
fi
if [ "${SCRIPT_TEST_DIRECT_BINARY_SLOW:-0}" = 1 ] && [ "$is_direct" = 1 ] && [ "$is_sums" = 0 ]; then
  exit 28
fi
if [ "${SCRIPT_TEST_DIRECT_SUMS_FAIL:-0}" = 1 ] && [ "$is_direct" = 1 ] && [ "$is_sums" = 1 ]; then
  exit 22
fi
if [ "$is_sums" = 1 ]; then
  cp "$SCRIPT_TEST_FIXTURES/SHA256SUMS" "$out"
else
  cp "$SCRIPT_TEST_FIXTURES/$SCRIPT_TEST_ASSET" "$out"
fi
exit 0
EOF
  chmod 0755 "$FAKEBIN/curl"

  cat > "$FAKEBIN/systemctl" <<'EOF'
#!/bin/sh
printf 'systemctl %s\n' "$*" >> "$SCRIPT_TEST_LOG"
case "${1:-}" in
  list-unit-files) exit 0 ;;
  list-units) exit 0 ;;
  cat)
    if [ "${SCRIPT_TEST_SYSTEMD_CAT:-0}" = 1 ]; then
      printf '[Service]\nExecStart=%s -e http://old -t old\n' "$SCRIPT_TEST_TARGET"
      exit 0
    fi
    exit 1
    ;;
  restart)
    [ "${SCRIPT_TEST_SYSTEMD_RESTART_FAIL:-0}" = 1 ] && exit 1
    exit 0
    ;;
  is-active)
    [ "${SCRIPT_TEST_HEALTH_FAIL:-0}" = 1 ] && exit 1
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF
  chmod 0755 "$FAKEBIN/systemctl"

  cat > "$FAKEBIN/service" <<'EOF'
#!/bin/sh
printf 'service %s\n' "$*" >> "$SCRIPT_TEST_LOG"
case "${2:-}" in
  start|restart)
    [ "${SCRIPT_TEST_SERVICE_START_FAIL:-0}" = 1 ] && exit 1
    ;;
esac
exit 0
EOF
  chmod 0755 "$FAKEBIN/service"

  cat > "$FAKEBIN/ps" <<'EOF'
#!/bin/sh
if [ "$*" = "-p 1 -o comm=" ]; then
  printf 'systemd\n'
  exit 0
fi
exec /usr/bin/ps "$@"
EOF
  chmod 0755 "$FAKEBIN/ps"

  cat > "$FAKEBIN/uname" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -s|"") printf '%s\n' "${SCRIPT_TEST_UNAME_S:-Linux}" ;;
  -m) printf '%s\n' "${SCRIPT_TEST_UNAME_M:-x86_64}" ;;
  *) exec /usr/bin/uname "$@" ;;
esac
EOF
  chmod 0755 "$FAKEBIN/uname"

  cat > "$FAKEBIN/id" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -u) printf '%s\n' "${SCRIPT_TEST_UID:-0}" ;;
  *) exec /usr/bin/id "$@" ;;
esac
EOF
  chmod 0755 "$FAKEBIN/id"

  cat > "$FAKEBIN/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
  chmod 0755 "$FAKEBIN/sleep"

  cat > "$FAKEBIN/date" <<'EOF'
#!/bin/sh
printf '20260502010101\n'
EOF
  chmod 0755 "$FAKEBIN/date"
}

run_env() {
  env -u EUID \
    SCRIPT_TEST_LOG="$LOG" \
    SCRIPT_TEST_FIXTURES="$FIXTURES" \
    SCRIPT_TEST_ASSET="$ASSET" \
    SCRIPT_TEST_UNAME_S="${SCRIPT_TEST_UNAME_S:-Linux}" \
    SCRIPT_TEST_UNAME_M="${SCRIPT_TEST_UNAME_M:-x86_64}" \
    KOMARI_ELF_PROBE_FILE="${KOMARI_ELF_PROBE_FILE:-}" \
    SCRIPT_TEST_PREFLIGHT_ERROR="${SCRIPT_TEST_PREFLIGHT_ERROR:-}" \
    SCRIPT_TEST_PREFLIGHT_RC="${SCRIPT_TEST_PREFLIGHT_RC:-9}" \
    SCRIPT_TEST_DIRECT_BINARY_FAIL="${SCRIPT_TEST_DIRECT_BINARY_FAIL:-0}" \
    SCRIPT_TEST_DIRECT_SUMS_FAIL="${SCRIPT_TEST_DIRECT_SUMS_FAIL:-0}" \
    SCRIPT_TEST_DIRECT_BINARY_SLOW="${SCRIPT_TEST_DIRECT_BINARY_SLOW:-0}" \
    SCRIPT_TEST_SYSTEMD_CAT="${SCRIPT_TEST_SYSTEMD_CAT:-0}" \
    SCRIPT_TEST_TARGET="${SCRIPT_TEST_TARGET:-}" \
    SCRIPT_TEST_SYSTEMD_RESTART_FAIL="${SCRIPT_TEST_SYSTEMD_RESTART_FAIL:-0}" \
    SCRIPT_TEST_HEALTH_FAIL="${SCRIPT_TEST_HEALTH_FAIL:-0}" \
    SCRIPT_TEST_SERVICE_START_FAIL="${SCRIPT_TEST_SERVICE_START_FAIL:-0}" \
    SCRIPT_TEST_UID="${SCRIPT_TEST_UID:-0}" \
    HOME="${SCRIPT_TEST_HOME:-${HOME:-/tmp}}" \
    XDG_CONFIG_HOME="${SCRIPT_TEST_XDG_CONFIG_HOME:-}" \
    XDG_DATA_HOME="${SCRIPT_TEST_XDG_DATA_HOME:-}" \
    PATH="$FAKEBIN:${SCRIPT_TEST_SYSTEM_PATH:-/usr/sbin:/usr/bin:/sbin:/bin}" \
    "$@"
}

run_release_script() {
  case "$1" in
    install.sh)
      run_env sh "$ROOT/$1" --install-dir "$INSTALL_DIR" --install-service-name "$SERVICE" -e http://server -t token
      ;;
    replace.sh|update-binary.sh)
      run_env sh "$ROOT/$1" --binary "$INSTALL_DIR/agent" --service "$SERVICE"
      ;;
  esac
}

check_asset_selection() (
  SCRIPT_TEST_UNAME_S="$1"
  SCRIPT_TEST_UNAME_M="$2"
  expected_asset="$3"
  shift 3
  for asset_script do
    setup_case "asset-$SCRIPT_TEST_UNAME_S-$SCRIPT_TEST_UNAME_M-$expected_asset-${asset_script%.sh}" "$expected_asset"
    # Stop at preflight so foreign-OS cases never configure services on the host.
    write_bad_preflight_asset "$FIXTURES/$ASSET"
    if run_release_script "$asset_script" > "$CASE/output" 2>&1 ||
      ! grep -Fx "curl https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET" "$LOG" >/dev/null ||
      ! assert_file_contains "$CASE/output" 'exit 9): preflight stderr'; then
      printf '%s failed to select %s for %s %s\n' "$asset_script" "$ASSET" "$SCRIPT_TEST_UNAME_S" "$SCRIPT_TEST_UNAME_M" >&2
      cat "$CASE/output" "$LOG" >&2
      return 1
    fi
  done
)

check_linux_asset() {
  check_asset_selection Linux "$1" "$2" install.sh replace.sh update-binary.sh
}

test_mips_asset_selection() {
  write_fake_elf_header "$BASE/elf32-le" 1 1
  write_fake_elf_header "$BASE/elf32-be" 1 2
  write_fake_elf_header "$BASE/elf64-le" 2 1
  write_fake_elf_header "$BASE/elf64-be" 2 2
  KOMARI_ELF_PROBE_FILE="$BASE/elf32-le" check_linux_asset mips komari-agent-linux-mipsel &&
    KOMARI_ELF_PROBE_FILE="$BASE/elf32-be" check_linux_asset mips komari-agent-linux-mips &&
    KOMARI_ELF_PROBE_FILE="$BASE/elf64-le" check_linux_asset mips64 komari-agent-linux-mips64el &&
    KOMARI_ELF_PROBE_FILE="$BASE/elf64-be" check_linux_asset mips64 komari-agent-linux-mips64 &&
    KOMARI_ELF_PROBE_FILE="$BASE/elf32-be" check_linux_asset mipsel komari-agent-linux-mipsel &&
    KOMARI_ELF_PROBE_FILE="$BASE/elf64-be" check_linux_asset mips64el komari-agent-linux-mips64el
}

test_mips_probe_fallbacks() (
  SCRIPT_TEST_SYSTEM_PATH="$BASE/mips-probe-tools"
  mkdir -p "$SCRIPT_TEST_SYSTEM_PATH"
  host_sh=$(command -v sh) || return 1
  for tool in sh awk chmod cp dd dirname grep head mkdir rm sha256sum tr; do
    tool_path=$(command -v "$tool") || return 1
    printf '#!%s\nexec "%s" "$@"\n' "$host_sh" "$tool_path" > "$SCRIPT_TEST_SYSTEM_PATH/$tool" || return 1
    chmod 0755 "$SCRIPT_TEST_SYSTEM_PATH/$tool" || return 1
  done
  write_fake_elf_header "$BASE/fallback-le" 2 1
  write_fake_elf_header "$BASE/fallback-be" 2 2
  KOMARI_ELF_PROBE_FILE="$BASE/fallback-le" check_linux_asset mips64 komari-agent-linux-mips64el || return 1
  cat > "$SCRIPT_TEST_SYSTEM_PATH/opkg" <<'EOF'
#!/bin/sh
[ "$*" = print-architecture ] || exit 1
printf 'arch all 1\narch mipsel_24kc 10\n'
EOF
  chmod 0755 "$SCRIPT_TEST_SYSTEM_PATH/opkg"
  printf 'not an ELF file\n' > "$BASE/fallback-opkg"
  KOMARI_ELF_PROBE_FILE="$BASE/fallback-be" check_linux_asset mips64 komari-agent-linux-mips64 &&
    KOMARI_ELF_PROBE_FILE="$BASE/fallback-opkg" check_linux_asset mips komari-agent-linux-mipsel
)

test_linux_asset_matrix() {
  check_linux_asset i586 komari-agent-linux-386 &&
    check_linux_asset armv5tel komari-agent-linux-arm &&
    check_linux_asset armv7l komari-agent-linux-arm &&
    check_linux_asset aarch64 komari-agent-linux-arm64 &&
    check_linux_asset riscv64 komari-agent-linux-riscv64 &&
    check_linux_asset s390x komari-agent-linux-s390x &&
    check_linux_asset loongarch64 komari-agent-linux-loong64
}

test_non_linux_asset_matrix() {
  check_asset_selection FreeBSD x86_64 komari-agent-freebsd-amd64 install.sh update-binary.sh &&
    check_asset_selection FreeBSD i386 komari-agent-freebsd-386 install.sh update-binary.sh &&
    check_asset_selection FreeBSD armv7 komari-agent-freebsd-arm install.sh update-binary.sh &&
    check_asset_selection Darwin arm64 komari-agent-darwin-arm64 install.sh update-binary.sh
}

check_unsupported_target() (
  setup_case "unsupported-$1-$2-${3%.sh}"
  if SCRIPT_TEST_UNAME_S="$1" SCRIPT_TEST_UNAME_M="$2" run_release_script "$3" > "$CASE/output" 2>&1 ||
    ! assert_file_contains "$CASE/output" "$4" || [ -s "$LOG" ]; then
    printf '%s accepted unsupported target %s %s or emitted the wrong diagnostic\n' "$3" "$1" "$2" >&2
    cat "$CASE/output" "$LOG" >&2
    return 1
  fi
)

test_unsupported_os_arch_pairs() {
  for target_script in install.sh update-binary.sh; do
    for machine in mips riscv64; do
      check_unsupported_target FreeBSD "$machine" "$target_script" 'not supported on freebsd' || return 1
    done
    for machine in i386 armv7 mips; do
      check_unsupported_target Darwin "$machine" "$target_script" 'not supported on darwin' || return 1
    done
  done
  check_unsupported_target FreeBSD x86_64 replace.sh 'supports Linux/OpenWrt only' &&
    check_unsupported_target Darwin arm64 replace.sh 'supports Linux/OpenWrt only'
}

assert_preflight_diagnostic() {
  assert_file_contains "$CASE/output" "failed binary preflight for linux/amd64 (exit $1): $2" &&
    assert_file_not_contains "$CASE/output" 'second stderr line' &&
    assert_file_not_contains "$CASE/output" 'preflight stdout'
}

assert_direct_download_only() {
  release_url="https://github.com/luodaoyi/komari-zig-agent/releases/latest/download"
  [ "$(grep '^curl ' "$LOG")" = "$(printf 'curl %s/%s\ncurl %s/SHA256SUMS\n' "$release_url" "$ASSET" "$release_url")" ]
}

test_install_direct_success() {
  setup_case install_direct
  printf 'old-agent\n' > "$INSTALL_DIR/agent"
  run_env sh "$ROOT/install.sh" --install-dir "$INSTALL_DIR" --install-service-name "$SERVICE" -e http://server -t token >/dev/null
  [ -x "$INSTALL_DIR/agent" ] &&
    assert_file_contains "/etc/systemd/system/${SERVICE}.service" "ExecStart=$INSTALL_DIR/agent -e http://server -t token" &&
    assert_file_contains "$LOG" "curl https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET" &&
    assert_file_not_contains "$LOG" "curl https://gh.llkk.cc/"
}

test_install_systemd_user_success() {
  setup_case install_systemd_user
  user_home="$CASE/home"
  user_config="$CASE/config"
  user_data="$CASE/data"
  mkdir -p "$user_home" "$user_config" "$user_data"
  SCRIPT_TEST_UID=1000 \
    SCRIPT_TEST_HOME="$user_home" \
    SCRIPT_TEST_XDG_CONFIG_HOME="$user_config" \
    SCRIPT_TEST_XDG_DATA_HOME="$user_data" \
    run_env sh "$ROOT/install.sh" --install-service-name "$SERVICE" \
      -e http://server -t token >/dev/null
  user_agent="$user_data/komari/agent"
  user_unit="$user_config/systemd/user/${SERVICE}.service"
  [ -x "$user_agent" ] &&
    assert_file_contains "$user_unit" "ExecStart=$user_agent -e http://server -t token" &&
    assert_file_contains "$user_unit" "WantedBy=default.target" &&
    assert_file_not_contains "$user_unit" "User=root" &&
    assert_file_contains "$LOG" "systemctl --user show-environment" &&
    assert_file_contains "$LOG" "systemctl --user enable --now ${SERVICE}.service"
}

test_install_proxy_fallback_success() {
  setup_case install_proxy
  SCRIPT_TEST_DIRECT_BINARY_FAIL=1 run_env sh "$ROOT/install.sh" --install-dir "$INSTALL_DIR" --install-service-name "$SERVICE" -e http://server -t token >/dev/null
  [ -x "$INSTALL_DIR/agent" ] &&
    assert_file_contains "$LOG" "curl https://gh.llkk.cc/https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET"
}

test_install_slow_direct_switches_to_proxy_once() {
  setup_case install_slow_direct
  SCRIPT_TEST_DIRECT_BINARY_SLOW=1 run_env sh "$ROOT/install.sh" --install-dir "$INSTALL_DIR" --install-service-name "$SERVICE" -e http://server -t token >/dev/null
  direct_count="$(grep -Fx "curl https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET" "$LOG" | wc -l | tr -d ' ')"
  [ "$direct_count" = 1 ] &&
    assert_file_contains "$LOG" "curl https://gh.llkk.cc/https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET" &&
    assert_file_contains "$LOG" "--max-time 20" &&
    assert_file_contains "$LOG" "--speed-limit 1024" &&
    assert_file_contains "$LOG" "--speed-time 10"
}

test_install_explicit_proxy_success() {
  setup_case install_explicit_proxy
  run_env sh "$ROOT/install.sh" --install-dir "$INSTALL_DIR" --install-service-name "$SERVICE" --install-ghproxy https://proxy.local -e http://server -t token >/dev/null
  [ -x "$INSTALL_DIR/agent" ] &&
    assert_file_contains "$LOG" "curl https://proxy.local/https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET"
}

test_install_checksum_failure() {
  setup_case install_checksum_fail
  write_bad_checksum
  if run_env sh "$ROOT/install.sh" --install-dir "$INSTALL_DIR" --install-service-name "$SERVICE" -e http://server -t token >/dev/null 2>&1; then
    return 1
  fi
  [ ! -f "$INSTALL_DIR/agent" ]
}

test_install_preflight_failure() {
  setup_case install_preflight_fail
  write_bad_preflight_asset "$FIXTURES/$ASSET"
  if run_release_script install.sh > "$CASE/output" 2>&1; then
    return 1
  fi
  [ ! -f "$INSTALL_DIR/agent" ] &&
    assert_preflight_diagnostic 9 'preflight stderr' &&
    assert_file_not_contains "$CASE/output" 'likely architecture/endianness mismatch' &&
    assert_direct_download_only
}

test_replace_direct_success() {
  setup_case replace_direct
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  run_env sh "$ROOT/replace.sh" --binary "$target" --service "$SERVICE" >/dev/null
  assert_file_contains "$target" "komari test agent" &&
    assert_no_backup_files "$INSTALL_DIR"
}

test_replace_proxy_fallback_success() {
  setup_case replace_proxy
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  SCRIPT_TEST_DIRECT_BINARY_FAIL=1 run_env sh "$ROOT/replace.sh" --binary "$target" --service "$SERVICE" >/dev/null
  assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$LOG" "curl https://gh.llkk.cc/https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET"
}

test_replace_slow_direct_switches_to_proxy_once() {
  setup_case replace_slow_direct
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  SCRIPT_TEST_DIRECT_BINARY_SLOW=1 run_env sh "$ROOT/replace.sh" --binary "$target" --service "$SERVICE" >/dev/null
  direct_count="$(grep -Fx "curl https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET" "$LOG" | wc -l | tr -d ' ')"
  [ "$direct_count" = 1 ] &&
    assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$LOG" "curl https://gh.llkk.cc/https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET" &&
    assert_file_contains "$LOG" "--max-time 20" &&
    assert_file_contains "$LOG" "--speed-limit 1024"
}

test_replace_proxy_checksum_fallback_success() {
  setup_case replace_proxy_sums
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  SCRIPT_TEST_DIRECT_BINARY_FAIL=1 SCRIPT_TEST_DIRECT_SUMS_FAIL=1 run_env sh "$ROOT/replace.sh" --binary "$target" --service "$SERVICE" >/dev/null
  assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$LOG" "curl https://gh.llkk.cc/https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/SHA256SUMS"
}

test_replace_checksum_failure_keeps_old() {
  setup_case replace_checksum_fail
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  write_bad_checksum
  if run_env sh "$ROOT/replace.sh" --binary "$target" --service "$SERVICE" >/dev/null 2>&1; then
    return 1
  fi
  assert_file_contains "$target" "old-agent" &&
    assert_file_not_contains "$target" "komari test agent"
}

test_replace_preflight_failure_keeps_old() {
  setup_case replace_preflight_fail
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  write_bad_preflight_asset "$FIXTURES/$ASSET"
  if SCRIPT_TEST_PREFLIGHT_RC=126 run_release_script replace.sh > "$CASE/output" 2>&1; then
    return 1
  fi
  assert_file_contains "$target" "old-agent" &&
    assert_file_not_contains "$target" "komari test agent" &&
    assert_preflight_diagnostic 126 'preflight stderr' &&
    assert_file_contains "$CASE/output" 'likely architecture/endianness mismatch for linux/amd64' &&
    assert_direct_download_only
}

test_replace_start_failure_leaves_new_no_backup() {
  setup_case replace_start_fail
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  if SCRIPT_TEST_SERVICE_START_FAIL=1 run_env sh "$ROOT/replace.sh" --binary "$target" --service "$SERVICE" >"$CASE/output" 2>&1; then
    return 1
  fi
  assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$CASE/output" "new binary retained" &&
    assert_no_backup_files "$INSTALL_DIR"
}

test_replace_systemd_failures_leave_new_no_backup() {
  for failure in restart health; do
    setup_case "replace_systemd_$failure"
    target="$INSTALL_DIR/agent"
    printf 'old-agent\n' > "$target"
    if SCRIPT_TEST_TARGET="$target" SCRIPT_TEST_SYSTEMD_CAT=1 \
      SCRIPT_TEST_SYSTEMD_RESTART_FAIL="$([ "$failure" = restart ] && echo 1 || echo 0)" \
      SCRIPT_TEST_HEALTH_FAIL="$([ "$failure" = health ] && echo 1 || echo 0)" \
      run_env sh "$ROOT/replace.sh" --binary "$target" --service "$SERVICE" >"$CASE/output" 2>&1; then
      return 1
    fi
    assert_file_contains "$target" "komari test agent" || return 1
    assert_file_contains "$CASE/output" "new binary retained" || return 1
    assert_no_backup_files "$INSTALL_DIR" || return 1
    [ "$(grep -c "systemctl restart " "$LOG")" = 1 ] || return 1
  done
}

test_replace_preserves_existing_backups() {
  setup_case replace_existing_backup
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  printf 'historical-backup\n' > "$target.go-backup.previous"
  printf 'historical-bak\n' > "$target.bak"
  run_env sh "$ROOT/replace.sh" --binary "$target" --service "$SERVICE" >/dev/null || return 1
  assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$target.go-backup.previous" "historical-backup" &&
    assert_file_contains "$target.bak" "historical-bak" &&
    [ "$(find "$INSTALL_DIR" -type f | wc -l)" -eq 3 ]
}

test_replace_systemd_discovery() {
  setup_case replace_systemd_find
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  SCRIPT_TEST_TARGET="$target" SCRIPT_TEST_SYSTEMD_CAT=1 run_env sh "$ROOT/replace.sh" --service "$SERVICE" >/dev/null
  assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$LOG" "systemctl cat ${SERVICE}.service"
}

assert_no_backup_files() {
  dir="$1"
  ! find "$dir" \( -name '*.go-backup.*' -o -name '*.bak' -o -name '*.zig-new.*' \) | grep . >/dev/null 2>&1
}

test_update_binary_direct_success_no_backup() {
  setup_case update_binary_direct
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  SCRIPT_TEST_TARGET="$target" SCRIPT_TEST_SYSTEMD_CAT=1 run_env sh "$ROOT/update-binary.sh" --binary "$target" --service "$SERVICE" >/dev/null
  assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$LOG" "systemctl stop ${SERVICE}.service" &&
    assert_file_contains "$LOG" "systemctl restart ${SERVICE}.service" &&
    assert_no_backup_files "$INSTALL_DIR"
}

test_update_binary_slow_direct_switches_to_proxy_once() {
  setup_case update_binary_slow_direct
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  SCRIPT_TEST_TARGET="$target" SCRIPT_TEST_SYSTEMD_CAT=1 SCRIPT_TEST_DIRECT_BINARY_SLOW=1 run_env sh "$ROOT/update-binary.sh" --binary "$target" --service "$SERVICE" >/dev/null
  direct_count="$(grep -Fx "curl https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET" "$LOG" | wc -l | tr -d ' ')"
  [ "$direct_count" = 1 ] &&
    assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$LOG" "curl https://gh.llkk.cc/https://github.com/luodaoyi/komari-zig-agent/releases/latest/download/$ASSET" &&
    assert_file_contains "$LOG" "--max-time 20" &&
    assert_file_contains "$LOG" "--speed-limit 1024" &&
    assert_no_backup_files "$INSTALL_DIR"
}

test_update_binary_systemd_discovery_preserves_service() {
  setup_case update_binary_systemd_find
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  SCRIPT_TEST_TARGET="$target" SCRIPT_TEST_SYSTEMD_CAT=1 run_env sh "$ROOT/update-binary.sh" --service "$SERVICE" >/dev/null
  assert_file_contains "$target" "komari test agent" &&
    assert_file_contains "$LOG" "systemctl cat ${SERVICE}.service" &&
    assert_file_contains "$LOG" "systemctl stop ${SERVICE}.service" &&
    assert_file_contains "$LOG" "systemctl restart ${SERVICE}.service" &&
    assert_no_backup_files "$INSTALL_DIR"
}

test_update_binary_checksum_failure_keeps_old_no_backup() {
  setup_case update_binary_checksum_fail
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  write_bad_checksum
  if run_env sh "$ROOT/update-binary.sh" --binary "$target" --service "$SERVICE" >/dev/null 2>&1; then
    return 1
  fi
  assert_file_contains "$target" "old-agent" &&
    assert_file_not_contains "$target" "komari test agent" &&
    assert_no_backup_files "$INSTALL_DIR"
}

test_update_binary_preflight_failure_keeps_old_no_backup() {
  setup_case update_binary_preflight_fail
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  write_bad_preflight_asset "$FIXTURES/$ASSET"
  if SCRIPT_TEST_PREFLIGHT_ERROR='Exec format error' run_release_script update-binary.sh > "$CASE/output" 2>&1; then
    return 1
  fi
  assert_file_contains "$target" "old-agent" &&
    assert_file_not_contains "$target" "komari test agent" &&
    assert_no_backup_files "$INSTALL_DIR" &&
    assert_preflight_diagnostic 9 'Exec format error' &&
    assert_file_contains "$CASE/output" 'likely architecture/endianness mismatch for linux/amd64' &&
    assert_direct_download_only
}

test_preflight_failure_stops_mirror_fallback() (
  KOMARI_GITHUB_PROXIES='https://mirror-one.invalid https://mirror-two.invalid'
  export KOMARI_GITHUB_PROXIES
  for mirror_script in install.sh replace.sh update-binary.sh; do
    setup_case "mirror-preflight-${mirror_script%.sh}"
    write_bad_preflight_asset "$FIXTURES/$ASSET"
    if SCRIPT_TEST_DIRECT_BINARY_FAIL=1 run_release_script "$mirror_script" > "$CASE/output" 2>&1; then
      return 1
    fi
    assert_preflight_diagnostic 9 'preflight stderr' || return 1
    if grep -F 'curl-args -fL ' "$LOG" | grep -F 'https://mirror-two.invalid/' >/dev/null; then
      return 1
    fi
  done
)

test_update_binary_restart_failure_leaves_new_no_backup() {
  setup_case update_binary_restart_fail
  target="$INSTALL_DIR/agent"
  printf 'old-agent\n' > "$target"
  chmod 0755 "$target"
  SCRIPT_TEST_TARGET="$target" SCRIPT_TEST_SYSTEMD_CAT=1 SCRIPT_TEST_SYSTEMD_RESTART_FAIL=1 \
    run_env sh "$ROOT/update-binary.sh" --binary "$target" --service "$SERVICE" >/dev/null 2>&1 && return 1
  assert_file_contains "$target" "komari test agent" &&
    assert_no_backup_files "$INSTALL_DIR"
}

run_test() {
  name="$1"
  if "$name" && {
    case "$name" in
      test_replace_preserves_existing_backups) true ;;
      test_replace_*|test_install_*) assert_no_backup_files "$INSTALL_DIR" ;;
      *) true ;;
    esac
  }; then
    ok "$name"
  else
    not_ok "$name"
  fi
}

mkdir -p "$BASE"

if [ "${1:-}" = --check-linux-asset ]; then
  check_linux_asset "$2" "$3"
  printf 'ok - all deployment scripts selected %s for Linux %s\n' "$3" "$2"
  exit 0
fi

run_test test_install_direct_success
run_test test_install_systemd_user_success
run_test test_install_proxy_fallback_success
run_test test_install_slow_direct_switches_to_proxy_once
run_test test_install_explicit_proxy_success
run_test test_install_checksum_failure
run_test test_install_preflight_failure
run_test test_replace_direct_success
run_test test_replace_proxy_fallback_success
run_test test_replace_slow_direct_switches_to_proxy_once
run_test test_replace_proxy_checksum_fallback_success
run_test test_replace_checksum_failure_keeps_old
run_test test_replace_preflight_failure_keeps_old
run_test test_replace_start_failure_leaves_new_no_backup
run_test test_replace_systemd_failures_leave_new_no_backup
run_test test_replace_preserves_existing_backups
run_test test_replace_systemd_discovery
run_test test_update_binary_direct_success_no_backup
run_test test_update_binary_slow_direct_switches_to_proxy_once
run_test test_update_binary_systemd_discovery_preserves_service
run_test test_update_binary_checksum_failure_keeps_old_no_backup
run_test test_update_binary_preflight_failure_keeps_old_no_backup
run_test test_update_binary_restart_failure_leaves_new_no_backup
run_test test_mips_asset_selection
run_test test_mips_probe_fallbacks
run_test test_linux_asset_matrix
run_test test_non_linux_asset_matrix
run_test test_unsupported_os_arch_pairs
run_test test_preflight_failure_stops_mirror_fallback

printf 'script tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
