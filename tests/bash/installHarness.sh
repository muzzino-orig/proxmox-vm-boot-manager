#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016
# Harness variables are consumed by functions eval'd from install.sh (SC2034),
# and the boot-script stub intentionally keeps a literal expansion (SC2016).
# Unit harness for bash functions extracted from proxmox/install.sh.
#
# Each case runs in its own subprocess with stubbed install/systemctl/rm/id/jq
# so the installer's idempotency, config-preservation, unit-enable logic, getty
# state management, legacy-hook cleanup and hookscript resolution can be
# verified without root privileges, real system paths, or a live Proxmox host.
# Usage: bash installHarness.sh <case-name>   (exit 0 = PASS, non-zero = FAIL)
set -u
# Merge stderr into stdout so err()/warn() messages are visible to assertions.
exec 2>&1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/proxmox/install.sh"
MUTATION_LOG="$(mktemp)"
TMP=""

cleanup() {
    command rm -rf "${TMP:-}"
    command rm -f "$MUTATION_LOG"
}
trap cleanup EXIT

CASE_NAME="${1:-}"

fail() { echo "FAIL [$CASE_NAME]: $1"; exit 1; }
assert_contains() { grep -qF -- "$1" <<< "$2" || fail "output did not contain: $1"; }
assert_not_contains() {
    if grep -qF -- "$1" <<< "$2"; then
        fail "output must NOT contain: $1"
    fi
}

# Extract every top-level function from install.sh (signature line to the first
# column-0 closing brace). install.sh keeps every nested block indented, so the
# first column-0 '}' is always the function terminator.
extract_all_fns() {
    awk '
        /^[a-zA-Z_][a-zA-Z0-9_]*\(\) \{/ { infn = 1 }
        infn { print }
        infn && /^\}/ { infn = 0 }
    ' "$SCRIPT"
}

# --- Stubs for mutating / privileged commands -----------------
id() { echo 0; }   # pretend root so the root-check passes
systemctl() { echo "SYSTEMCTL: $*" >> "$MUTATION_LOG"; return 0; }
rm() { echo "RM: $*" >> "$MUTATION_LOG"; return 0; }
jq() { printf '%s\n' "${JQ_HOOKSCRIPT-}"; }
install() {
    # install [-D|-d] [-o USER] [-g GRP] -m MODE SRC DST -> log + materialize.
    # -d creates DST as a directory; -D/-o/-g are accepted so the real
    # install.sh invocations parse correctly without root.
    local mode="644" src="" dst="" make_dir=0
    while [ $# -gt 0 ]; do
        case "$1" in
            -D) shift ;;
            -d) make_dir=1; shift ;;
            -m) mode="$2"; shift 2 ;;
            -o|-g) shift 2 ;;
            *) if [ -z "$src" ]; then src="$1"; else dst="$1"; fi; shift ;;
        esac
    done
    echo "INSTALL: ${src} -> ${dst} (${mode})" >> "$MUTATION_LOG"
    if [ "$make_dir" -eq 1 ]; then
        dir="${dst:-$src}"
        [ -n "$dir" ] && command mkdir -p "$dir"
    elif [ -n "$dst" ] && [ -n "$src" ] && [ -f "$src" ]; then
        command mkdir -p "$(dirname "$dst")"
        command cp "$src" "$dst"
        command chmod "$mode" "$dst"
    fi
    return 0
}

# Build a fresh sandbox tree and override install.sh's path/flag variables.
setup_tmp() {
    TMP="$(mktemp -d)"
    local REPO="$TMP/repo"
    mkdir -p "$REPO" "$TMP/usr/local/bin" "$TMP/etc/systemd/system" "$TMP/root"
    # Boot-script stub records a marker only when invoked with --sync, so the
    # Push-Sync assertion is meaningful (the --test validation run stays silent).
    cat > "$REPO/vm-boot-menu.sh" <<'BOOTSTUB'
#!/usr/bin/env bash
for a in "$@"; do if [ "$a" = "--sync" ]; then echo "BOOT_SYNC_RUN" >> "${MUTATION_LOG_PATH:-/dev/null}"; fi; done
BOOTSTUB
    command chmod 0755 "$REPO/vm-boot-menu.sh"
    printf '{"settings":{"hookscript":""}}\n' > "$REPO/vm-boot-menu.json.example"
    printf '#!/usr/bin/env bash\n' > "$REPO/pin-smt-1to1.sh"
    command chmod 0755 "$REPO/pin-smt-1to1.sh"
    printf '[Unit]\n' > "$REPO/vm-boot-menu.service"
    printf '[Unit]\n' > "$REPO/vm-boot-agent.service"
    printf '[Unit]\n' > "$REPO/vm-boot-sync.service"
    printf '[Unit]\n' > "$REPO/vm-boot-sync.timer"

    SCRIPT_DIR="$REPO"
    BOOT_SCRIPT_SRC="$REPO/vm-boot-menu.sh"
    BOOT_CONFIG_SRC="$REPO/vm-boot-menu.json.example"
    HOOKSCRIPT_SRC="$REPO/pin-smt-1to1.sh"
    MENU_SERVICE_SRC="$REPO/vm-boot-menu.service"
    AGENT_SERVICE_SRC="$REPO/vm-boot-agent.service"
    SYNC_SERVICE_SRC="$REPO/vm-boot-sync.service"
    SYNC_TIMER_SRC="$REPO/vm-boot-sync.timer"
    BIN_DIR="$TMP/usr/local/bin"
    SYSTEMD_DIR="$TMP/etc/systemd/system"
    BOOT_SCRIPT="$BIN_DIR/vm-boot-menu.sh"
    BOOT_CONFIG="$BIN_DIR/vm-boot-menu.json"
    MENU_SERVICE="$SYSTEMD_DIR/vm-boot-menu.service"
    AGENT_SERVICE="$SYSTEMD_DIR/vm-boot-agent.service"
    SYNC_SERVICE="$SYSTEMD_DIR/vm-boot-sync.service"
    SYNC_TIMER="$SYSTEMD_DIR/vm-boot-sync.timer"
    STORAGE_CFG="$TMP/storage.cfg"
    STATE_DIR="$TMP/var/lib/vm-boot-menu"
    GETTY_STATE_FILE="$STATE_DIR/getty-tty1.state"
    HOOKSCRIPT_DST=""
    DRY_RUN=0; NO_SYNC=1; NO_SMT=0; UNINSTALL=0; PURGE_CONFIG=0; ENABLE_MENU=0; DISABLE_MENU=0; DISABLE_AGENT=0; CLEAN_LEGACY=0
    CONFIG_SRC=""; SNIPPETS_DIR=""; JQ_HOOKSCRIPT=""
    RESOLVED_SNIPPETS_DIR=""; RESOLVED_STORAGE=""; GETTY_ORIG_STATE=""; CONFIG_CREATED_FROM_TEMPLATE=0
    LEGACY_DROPIN_DIR="$TMP/etc/systemd/system/getty@tty1.service.d"
    LEGACY_PROFILE_FILES=("$TMP/root/.bash_profile" "$TMP/root/.profile" "$TMP/root/.bashrc")
    LEGACY_BACKUP_ROOT="$TMP/root"

    cat > "$STORAGE_CFG" <<'CFG'
dir: local
    path /var/lib/pve/local
    content iso,vzdump

btrfs: local-btrfs
    path /mnt/pve/local-btrfs
    content images,snippets
CFG
    export MUTATION_LOG_PATH="$MUTATION_LOG"
}

eval "$(extract_all_fns)"

case "$CASE_NAME" in
  dry-run-no-mutations)
    setup_tmp
    DRY_RUN=1
    out="$(do_install)"
    [ ! -s "$MUTATION_LOG" ] || fail "dry-run must not mutate (log: $(cat "$MUTATION_LOG"))"
    assert_contains "[DRY-RUN] install" "$out"
    assert_contains "Installazione completata" "$out"
    ;;

  preflight-missing-source)
    setup_tmp
    command rm -f "$MENU_SERVICE_SRC"
    rc=0
    out="$(preflight_install 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || fail "must return 1 for a missing source (rc=$rc)"
    assert_contains "Asset sorgente mancante" "$out"
    ;;

  config-not-overwritten)
    setup_tmp
    printf '{"real":"production config"}\n' > "$BOOT_CONFIG"
    out="$(install_config 2>&1)"
    assert_contains "non sovrascritta" "$out"
    assert_contains '"real":"production config"' "$(cat "$BOOT_CONFIG")"
    ;;

  config-created-when-absent)
    setup_tmp
    out="$(install_config 2>&1)"
    [ -f "$BOOT_CONFIG" ] || fail "config must be created when absent"
    assert_contains "Config creata da template" "$out"
    assert_contains '"settings"' "$(cat "$BOOT_CONFIG")"
    ;;

  units-default-enable)
    setup_tmp
    ENABLE_MENU=0
    install_units >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "SYSTEMCTL: daemon-reload" "$log"
    assert_contains "SYSTEMCTL: enable vm-boot-agent.service" "$log"
    assert_contains "SYSTEMCTL: restart vm-boot-agent.service" "$log"
    assert_contains "SYSTEMCTL: enable vm-boot-sync.timer" "$log"
    assert_contains "SYSTEMCTL: restart vm-boot-sync.timer" "$log"
    assert_not_contains "enable vm-boot-menu.service" "$log"
    ;;

  units-disable-agent)
    setup_tmp
    DISABLE_AGENT=1
    install_units >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "SYSTEMCTL: disable --now vm-boot-agent.service" "$log"
    assert_not_contains "enable vm-boot-agent.service" "$log"
    assert_not_contains "restart vm-boot-agent.service" "$log"
    assert_contains "SYSTEMCTL: enable vm-boot-sync.timer" "$log"
    assert_contains "SYSTEMCTL: restart vm-boot-sync.timer" "$log"
    ;;

  units-enable-menu)
    setup_tmp
    ENABLE_MENU=1
    out="$(install_units 2>&1)"
    log="$(cat "$MUTATION_LOG")"
    assert_contains "SYSTEMCTL: enable vm-boot-menu.service" "$log"
    assert_contains "getty@tty1" "$out"
    ;;

  disable-menu-restores-getty)
    setup_tmp
    mkdir -p "$STATE_DIR"
    printf 'enabled\n' > "$GETTY_STATE_FILE"
    DISABLE_MENU=1
    install_units >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "SYSTEMCTL: disable vm-boot-menu.service" "$log"
    assert_contains "SYSTEMCTL: enable getty@tty1.service" "$log"
    ;;

  snippets-explicit-dir)
    setup_tmp
    SNIPPETS_DIR="/custom/snippets"
    resolve_snippets_target
    [ "$RESOLVED_SNIPPETS_DIR" = "/custom/snippets" ] || fail "expected /custom/snippets, got '$RESOLVED_SNIPPETS_DIR'"
    ;;

  snippets-from-storage-cfg)
    setup_tmp
    JQ_HOOKSCRIPT="local-btrfs:snippets/pin-smt-1to1.sh"
    resolve_snippets_target
    [ "$RESOLVED_SNIPPETS_DIR" = "/mnt/pve/local-btrfs/snippets" ] || fail "expected /mnt/pve/local-btrfs/snippets, got '$RESOLVED_SNIPPETS_DIR'"
    ;;

  snippets-undeterminable)
    setup_tmp
    JQ_HOOKSCRIPT=""
    printf 'dir: nodir\n    path /mnt/nodir\n    content iso,vzdump\n' > "$STORAGE_CFG"
    rc=0
    resolve_snippets_target || rc=$?
    [ "$rc" -eq 1 ] || fail "must return 1 when the snippet dir cannot be determined (rc=$rc)"
    ;;

  hookscript-skipped-no-smt)
    setup_tmp
    NO_SMT=1
    out="$(install_hookscript 2>&1)"
    assert_contains "saltato (--no-smt)" "$out"
    assert_not_contains "pin-smt-1to1.sh" "$(cat "$MUTATION_LOG")"
    ;;

  hookscript-installed)
    setup_tmp
    SNIPPETS_DIR="$TMP/custom-snippets"
    install_hookscript >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "pin-smt-1to1.sh" "$log"
    [ -f "$TMP/custom-snippets/pin-smt-1to1.sh" ] || fail "hookscript file must be materialized"
    ;;

  hookscript-undeterminable-skips)
    setup_tmp
    JQ_HOOKSCRIPT=""
    printf 'dir: nodir\n    path /mnt/nodir\n    content iso,vzdump\n' > "$STORAGE_CFG"
    out="$(install_hookscript 2>&1)"
    assert_contains "Directory snippet non determinata" "$out"
    assert_not_contains "pin-smt-1to1.sh" "$(cat "$MUTATION_LOG")"
    ;;

  getty-save-read-existing)
    setup_tmp
    mkdir -p "$STATE_DIR"
    printf 'enabled\n' > "$GETTY_STATE_FILE"
    save_getty_state_once
    [ "$GETTY_ORIG_STATE" = "enabled" ] || fail "expected enabled, got '$GETTY_ORIG_STATE'"
    ;;

  getty-save-creates-when-absent)
    setup_tmp
    save_getty_state_once
    [ -f "$GETTY_STATE_FILE" ] || fail "getty state file must be created when absent"
    [ -n "$GETTY_ORIG_STATE" ] || fail "GETTY_ORIG_STATE must be set"
    ;;

  getty-restore-enabled)
    setup_tmp
    mkdir -p "$STATE_DIR"
    printf 'enabled\n' > "$GETTY_STATE_FILE"
    restore_getty_state
    log="$(cat "$MUTATION_LOG")"
    assert_contains "SYSTEMCTL: enable getty@tty1.service" "$log"
    assert_contains "RM: -f $GETTY_STATE_FILE" "$log"
    ;;

  getty-restore-masked)
    setup_tmp
    mkdir -p "$STATE_DIR"
    printf 'masked\n' > "$GETTY_STATE_FILE"
    restore_getty_state
    log="$(cat "$MUTATION_LOG")"
    assert_contains "SYSTEMCTL: mask getty@tty1.service" "$log"
    ;;

  getty-restore-no-state)
    setup_tmp
    out="$(restore_getty_state 2>&1)"
    assert_contains "Nessuno stato precedente" "$out"
    ;;

  clean-profile-removes-legacy-hook)
    setup_tmp
    mkdir -p "$TMP/bak"
    cat > "$TMP/root/.bash_profile" <<'PROF'
# TTY1 autologin launcher
if [ "$(tty)" = "/dev/tty1" ]; then
    /usr/local/bin/vm-boot-menu.sh
fi
echo keepme
PROF
    clean_profile_file "$TMP/root/.bash_profile" "$TMP/bak"
    [ -f "$TMP/bak/.bash_profile.bak" ] || fail "backup must be created"
    ! grep -q "vm-boot-menu" "$TMP/root/.bash_profile" || fail "legacy hook must be removed"
    grep -q "keepme" "$TMP/root/.bash_profile" || fail "unrelated commands must be preserved"
    ;;

  clean-legacy-end-to-end)
    setup_tmp
    mkdir -p "$LEGACY_DROPIN_DIR"
    printf '[Service]\nExecStart=-/sbin/agetty --autologin root\n' > "$LEGACY_DROPIN_DIR/autologin.conf"
    printf 'echo keepme\n/usr/local/bin/vm-boot-menu.sh\n' > "$TMP/root/.bash_profile"
    CLEAN_LEGACY=1
    check_legacy_tty_hooks >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "RM: -f $LEGACY_DROPIN_DIR/autologin.conf" "$log"
    assert_contains "SYSTEMCTL: daemon-reload" "$log"
    ! grep -q "vm-boot-menu" "$TMP/root/.bash_profile" || fail "legacy profile hook must be removed"
    grep -q "keepme" "$TMP/root/.bash_profile" || fail "unrelated profile commands must be preserved"
    ;;

  legacy-detected-enable-menu-guard)
    setup_tmp
    mkdir -p "$LEGACY_DROPIN_DIR"
    printf '[Service]\nExecStart=-/sbin/agetty --autologin root\n' > "$LEGACY_DROPIN_DIR/autologin.conf"
    ENABLE_MENU=1
    CLEAN_LEGACY=0
    rc=0
    out="$(check_legacy_tty_hooks 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || fail "must return 1 when legacy detected and --enable-menu without --clean-legacy (rc=$rc)"
    assert_contains "Impossibile abilitare --enable-menu senza --clean-legacy" "$out"
    ;;

  uninstall-preserves-config)
    setup_tmp
    printf '[Unit]\n' > "$MENU_SERVICE"
    printf '[Unit]\n' > "$AGENT_SERVICE"
    printf '[Unit]\n' > "$SYNC_SERVICE"
    printf '[Unit]\n' > "$SYNC_TIMER"
    printf '#!/usr/bin/env bash\n' > "$BOOT_SCRIPT"; command chmod 0755 "$BOOT_SCRIPT"
    printf '{"real":"config"}\n' > "$BOOT_CONFIG"
    PURGE_CONFIG=0
    do_uninstall >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "RM: -f $MENU_SERVICE" "$log"
    assert_contains "RM: -f $AGENT_SERVICE" "$log"
    assert_contains "RM: -f $SYNC_SERVICE" "$log"
    assert_contains "RM: -f $SYNC_TIMER" "$log"
    assert_contains "RM: -f $BOOT_SCRIPT" "$log"
    assert_not_contains "RM: -f $BOOT_CONFIG" "$log"
    [ -f "$BOOT_CONFIG" ] || fail "config must be preserved without --purge-config"
    ;;

  uninstall-purge-config)
    setup_tmp
    printf '[Unit]\n' > "$MENU_SERVICE"
    printf '[Unit]\n' > "$SYNC_SERVICE"
    printf '[Unit]\n' > "$SYNC_TIMER"
    printf '#!/usr/bin/env bash\n' > "$BOOT_SCRIPT"; command chmod 0755 "$BOOT_SCRIPT"
    printf '{"real":"config"}\n' > "$BOOT_CONFIG"
    PURGE_CONFIG=1
    do_uninstall >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "RM: -f $BOOT_CONFIG" "$log"
    ;;

  full-install-sequence)
    setup_tmp
    NO_SYNC=1
    do_install >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "INSTALL:" "$log"
    assert_contains "vm-boot-menu.sh" "$log"
    assert_contains "vm-boot-menu.service" "$log"
    assert_contains "vm-boot-sync.timer" "$log"
    assert_contains "SYSTEMCTL: daemon-reload" "$log"
    assert_contains "SYSTEMCTL: enable vm-boot-agent.service" "$log"
    assert_contains "SYSTEMCTL: restart vm-boot-agent.service" "$log"
    assert_contains "SYSTEMCTL: enable vm-boot-sync.timer" "$log"
    assert_contains "SYSTEMCTL: restart vm-boot-sync.timer" "$log"
    assert_not_contains "enable vm-boot-menu.service" "$log"
    [ -f "$BOOT_CONFIG" ] || fail "config must be created during install"
    ;;

  upgrade-restarts-agent-and-timer)
    setup_tmp
    printf '{"real":"production config"}\n' > "$BOOT_CONFIG"
    NO_SYNC=1
    do_install >/dev/null 2>&1
    : > "$MUTATION_LOG"
    out="$(do_install 2>&1)"
    log="$(cat "$MUTATION_LOG")"
    assert_contains "non sovrascritta" "$out"
    assert_contains '"real":"production config"' "$(cat "$BOOT_CONFIG")"
    assert_contains "SYSTEMCTL: daemon-reload" "$log"
    assert_contains "SYSTEMCTL: restart vm-boot-agent.service" "$log"
    assert_contains "SYSTEMCTL: restart vm-boot-sync.timer" "$log"
    ;;

  install-idempotent-config)
    setup_tmp
    NO_SYNC=1
    do_install >/dev/null 2>&1
    first="$(cat "$BOOT_CONFIG")"
    out="$(do_install 2>&1)"
    assert_contains "non sovrascritta" "$out"
    second="$(cat "$BOOT_CONFIG")"
    [ "$first" = "$second" ] || fail "config must not change on re-run"
    ;;

  sync-attempted)
    setup_tmp
    printf '{"settings":{"hookscript":""}}\n' > "$BOOT_CONFIG"
    NO_SYNC=0
    do_install >/dev/null
    log="$(cat "$MUTATION_LOG")"
    assert_contains "BOOT_SYNC_RUN" "$log"
    ;;

  *)
    echo "Unknown case: $CASE_NAME"
    exit 2
    ;;
esac

echo "PASS: $CASE_NAME"