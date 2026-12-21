#!/usr/bin/env bash
# Unit harness for bash functions extracted from proxmox/vm-boot-menu.sh.
#
# Each case runs in its own subprocess with stubbed curl/sleep/execute_profile
# so the boot-report dispatch (A3) and the State-Pull retry (A1) can be
# verified without a live Web App, root privileges or real hardware.
# Usage: bash harness.sh <case-name>   (exit 0 = PASS, non-zero = FAIL)
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/proxmox/vm-boot-menu.sh"
CURL_LOG="$(mktemp)"
trap 'rm -f "$CURL_LOG"' EXIT

# Harness-level default so extracted functions that reference $CONFIG_FILE in
# warning messages stay safe under `set -u` (sanitized placeholder, never asserted).
CONFIG_FILE="vm-boot-menu.json"

CASE_NAME="${1:-}"

fail() {
    echo "FAIL [$CASE_NAME]: $1"
    exit 1
}

assert_contains() {
    grep -qF -- "$1" <<< "$2" || fail "output did not contain: $1"
}

# Extracts a top-level bash function (from its signature line to the first
# column-0 closing brace) from the reference script.
extract_fn() {
    awk -v fn="$1" '
        $0 == fn "() {" { found = 1 }
        found { print }
        found && $0 == "}" { exit }
    ' "$SCRIPT"
}

# --- Stubs ---------------------------------------------------------------
warn() { echo "WARN: $1 $2"; }
sleep() { return 0; }  # no-op backoff keeps retry tests instant
curl() {
    echo "CURL_CALL: $*" >> "$CURL_LOG"
    printf '%s\n%s\n' "${CURL_BODY-}" "${CURL_CODE:-200}"
    return "${CURL_RC:-0}"
}
execute_profile() { echo "EXECUTE: $1"; return "${EXEC_RC:-0}"; }
execute_profile_locked() { execute_profile "$@"; }
invia_boot_report() { echo "REPORT: $1 $2 $3"; return 0; }

case "$CASE_NAME" in
  report-no-host)
    WEBAPP_HOST=""
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    eval "$(extract_fn invia_boot_report)"
    invia_boot_report "3" "executed" "remote" "detail" || fail "must return 0"
    [ ! -s "$CURL_LOG" ] || fail "curl must not be called without webapp_host"
    ;;

  report-no-token)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN=""
    eval "$(extract_fn invia_boot_report)"
    invia_boot_report "3" "executed" "remote" "detail" || fail "must return 0"
    [ ! -s "$CURL_LOG" ] || fail "curl must not be called without sync token"
    ;;

  report-ok)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    eval "$(extract_fn invia_boot_report)"
    invia_boot_report "3" "executed" "remote" "remote state-pull profile" || fail "must return 0"
    [ -s "$CURL_LOG" ] || fail "curl must be called"
    call="$(cat "$CURL_LOG")"
    assert_contains "/api/proxmox/boot-report" "$call"
    assert_contains '"profileId":"3"' "$call"
    assert_contains '"outcome":"executed"' "$call"
    assert_contains '"source":"remote"' "$call"
    assert_contains "Bearer test-token" "$call"
    ;;

  report-sanitize)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    eval "$(extract_fn invia_boot_report)"
    invia_boot_report 'bad"id x' "executed" "cli" "detail" || fail "must return 0"
    call="$(cat "$CURL_LOG")"
    assert_contains '"profileId":"badidx"' "$call"
    ;;

  report-curl-fail)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    CURL_RC=1
    eval "$(extract_fn invia_boot_report)"
    out="$(invia_boot_report "3" "failed" "remote" "detail")" || fail "must never fail the boot flow"
    assert_contains "W-NET-01" "$out"
    ;;

  pull-no-host)
    WEBAPP_HOST=""
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    eval "$(extract_fn controlla_profilo_remoto)"
    out="$(controlla_profilo_remoto)" || fail "must return 0"
    assert_contains "Web App non configurata" "$out"
    ;;

  pull-empty-body)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    CURL_BODY=""
    CURL_CODE=200
    declare -A PROFILE_EXISTS
    PROFILE_EXISTS[3]=1
    eval "$(extract_fn controlla_profilo_remoto)"
    out="$(controlla_profilo_remoto)" || fail "must return 0"
    assert_contains "Nessun profilo remoto prenotato" "$out"
    ;;

  pull-retry-exhausted)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    CURL_RC=7  # curl: couldn't connect
    eval "$(extract_fn controlla_profilo_remoto)"
    out="$(controlla_profilo_remoto)" || fail "must return 0"
    assert_contains "tentativo 1/4" "$out"
    assert_contains "tentativo 4/4" "$out"
    assert_contains "non raggiungibile dopo 4 tentativi" "$out"
    ;;

  pull-remote-profile)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    CURL_BODY='{"profile":"3"}'
    CURL_CODE=200
    FIRST_RUN=1
    declare -A PROFILE_EXISTS PROFILE_TYPE
    PROFILE_EXISTS[3]=1
    PROFILE_TYPE[3]="vm_profile"
    eval "$(extract_fn controlla_profilo_remoto)"
    controlla_profilo_remoto </dev/null || fail "must return 0 and stay in menu"
    [ "$FIRST_RUN" -eq 0 ] || fail "must clear FIRST_RUN after executing remote profile"
    ;;

  pull-remote-host-shell)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    CURL_BODY='{"profile":"7"}'
    CURL_CODE=200
    FIRST_RUN=1
    declare -A PROFILE_EXISTS PROFILE_TYPE
    PROFILE_EXISTS[7]=1
    PROFILE_TYPE[7]="host_shell"
    eval "$(extract_fn controlla_profilo_remoto)"
    controlla_profilo_remoto </dev/null
    fail "should have exited 0 after remote host_shell profile execution"
    ;;

  pull-invalid-json)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    CURL_BODY="not-json"
    CURL_CODE=200
    declare -A PROFILE_EXISTS
    PROFILE_EXISTS[3]=1
    eval "$(extract_fn controlla_profilo_remoto)"
    out="$(controlla_profilo_remoto)" || fail "must return 0"
    assert_contains "E-NET-02" "$out"
    ;;

  pull-profile-unknown)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    CURL_BODY='{"profile":"99"}'
    CURL_CODE=200
    declare -A PROFILE_EXISTS
    PROFILE_EXISTS[3]=1
    eval "$(extract_fn controlla_profilo_remoto)"
    out="$(controlla_profilo_remoto)" || fail "must return 0"
    assert_contains "E-NET-03" "$out"
    ;;

  pull-execute-fail)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    CURL_BODY='{"profile":"3"}'
    CURL_CODE=200
    EXEC_RC=1
    FIRST_RUN=1
    declare -A PROFILE_EXISTS PROFILE_TYPE
    PROFILE_EXISTS[3]=1
    PROFILE_TYPE[3]="vm_profile"
    eval "$(extract_fn controlla_profilo_remoto)"
    out="$(controlla_profilo_remoto </dev/null)" || fail "must return 0"
    # Echo the captured output so the E-EXEC-01 / REPORT markers are visible
    # to the vitest wrapper (which asserts on the harness stdout).
    printf '%s\n' "$out"
    assert_contains "E-EXEC-01" "$out"
    assert_contains "REPORT: 3 failed remote" "$out"
    ;;

  pull-http-500-retry)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
    CURL_BODY=""
    CURL_CODE=500
    eval "$(extract_fn controlla_profilo_remoto)"
    out="$(controlla_profilo_remoto)" || fail "must return 0"
    assert_contains "HTTP 500" "$out"
    assert_contains "tentativo 4/4" "$out"
    assert_contains "non raggiungibile dopo 4 tentativi" "$out"
    ;;

  live-report-ok)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    eval "$(extract_fn invia_live_command_report)"
    invia_live_command_report "cmd_123" "succeeded" "Profilo applicato" || fail "must return 0"
    call="$(cat "$CURL_LOG")"
    assert_contains "/api/proxmox/live-command" "$call"
    assert_contains '"commandId":"cmd_123"' "$call"
    assert_contains '"outcome":"succeeded"' "$call"
    assert_contains "Bearer test-token" "$call"
    ;;

  live-poll-apply-profile-ok)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    CURL_BODY='{"active":true,"command":{"id":"cmd_42","kind":"apply_profile","profileId":"2"}}'
    CURL_CODE=200
    run_live_subcommand() { echo "LIVE_SUB: $*"; return 0; }
    invia_live_command_report() { echo "LIVE_REPORT: $1|$2|$3"; return 0; }
    eval "$(extract_fn processa_live_command_once)"
    out="$(processa_live_command_once 5)" || fail "must return 0"
    assert_contains "LIVE_SUB: --profile 2" "$out"
    assert_contains "LIVE_REPORT: cmd_42|succeeded|" "$out"
    assert_contains "REPORT: 2 executed live" "$out"
    ;;

  live-poll-apply-profile-fail)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    CURL_BODY='{"active":true,"command":{"id":"cmd_43","kind":"apply_profile","profileId":"2"}}'
    CURL_CODE=200
    run_live_subcommand() { echo "[E-RAM-05] ERRORE: HugePages libere insufficienti"; return 1; }
    invia_live_command_report() { echo "LIVE_REPORT: $1|$2|$3"; return 0; }
    eval "$(extract_fn processa_live_command_once)"
    out="$(processa_live_command_once 5)" || fail "must return 0"
    assert_contains "LIVE_REPORT: cmd_43|failed|[E-RAM-05] ERRORE: HugePages libere insufficienti" "$out"
    assert_contains "REPORT: 2 failed live" "$out"
    ;;

  live-poll-start-vm-ok)
    WEBAPP_HOST="192.0.2.10"
    WEBAPP_PORT="3008"
    WEBAPP_SYNC_TOKEN="test-token"
    CURL_BODY='{"active":true,"command":{"id":"cmd_44","kind":"start_vm","vmid":105}}'
    CURL_CODE=200
    run_live_subcommand() { echo "LIVE_SUB: $*"; return 0; }
    invia_live_command_report() { echo "LIVE_REPORT: $1|$2|$3"; return 0; }
    eval "$(extract_fn processa_live_command_once)"
    out="$(processa_live_command_once 5)" || fail "must return 0"
    assert_contains "LIVE_SUB: --start-vm 105" "$out"
    assert_contains "LIVE_REPORT: cmd_44|succeeded|VM 105 avviata" "$out"
    ;;

  single-vm-gpu-conflict-vm)
    DRY_RUN=0
    BT_USB_ID=""
    RAM_POOL_SOURCE="fallback JSON"
    err() { echo "ERR: $1 $2"; }
    require_proxmox_runtime() { return 0; }
    run_cmd() { echo "RUN_CMD: $*"; return 0; }
    systemctl() { return 1; }
    eval "$(extract_fn expand_cpu_list_into)"
    qm() {
        case "$1" in
            status) echo "status: stopped"; return 0 ;;
            list) printf 'VMID NAME STATUS\n100 Gaming running\n105 Dev stopped\n'; return 0 ;;
            config)
                if [ "$2" = "105" ]; then
                    printf 'memory: 8192\nhostpci0: mapping=GPU\naffinity: 9-12\n'
                else
                    printf 'memory: 16384\nhostpci0: mapping=GPU\naffinity: 1-4\n'
                fi
                return 0
                ;;
        esac
    }
    eval "$(extract_fn avvia_singola_vm)"
    rc=0
    out="$(avvia_singola_vm 105 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || fail "must reject GPU conflict with exit 1 (rc=$rc)"
    assert_contains "E-HW-09" "$out"
    ;;

  single-vm-affinity-conflict)
    DRY_RUN=0
    BT_USB_ID=""
    RAM_POOL_SOURCE="fallback JSON"
    err() { echo "ERR: $1 $2"; }
    require_proxmox_runtime() { return 0; }
    run_cmd() { echo "RUN_CMD: $*"; return 0; }
    systemctl() { return 1; }
    eval "$(extract_fn expand_cpu_list_into)"
    qm() {
        case "$1" in
            status) echo "status: stopped"; return 0 ;;
            list) printf 'VMID NAME STATUS\n100 Gaming running\n105 Dev stopped\n'; return 0 ;;
            config)
                if [ "$2" = "105" ]; then
                    printf 'memory: 8192\naffinity: 3-6\n'
                else
                    printf 'memory: 16384\naffinity: 1-4\n'
                fi
                return 0
                ;;
        esac
    }
    eval "$(extract_fn avvia_singola_vm)"
    rc=0
    out="$(avvia_singola_vm 105 2>&1)" || rc=$?
    [ "$rc" -eq 1 ] || fail "must reject CPU affinity overlap with exit 1 (rc=$rc)"
    assert_contains "E-CPU-06" "$out"
    ;;

  single-vm-start-ok)
    DRY_RUN=0
    BT_USB_ID=""
    RAM_POOL_SOURCE="fallback JSON"
    err() { echo "ERR: $1 $2"; }
    require_proxmox_runtime() { return 0; }
    run_cmd() { echo "RUN_CMD: $*"; return 0; }
    systemctl() { return 1; }
    eval "$(extract_fn expand_cpu_list_into)"
    qm() {
        case "$1" in
            status) echo "status: stopped"; return 0 ;;
            list) printf 'VMID NAME STATUS\n100 Primary running\n105 Dev stopped\n'; return 0 ;;
            config)
                if [ "$2" = "105" ]; then
                    printf 'memory: 8192\naffinity: 5-8\n'
                else
                    printf 'memory: 16384\naffinity: 1-4\n'
                fi
                return 0
                ;;
        esac
    }
    eval "$(extract_fn avvia_singola_vm)"
    out="$(avvia_singola_vm 105 2>&1)" || fail "must succeed when no conflicts exist"
    assert_contains "RUN_CMD: qm start 105" "$out"
    ;;

  lock-no-fd-leak)
    TMP_DIR="$(mktemp -d)"
    LOCK_FILE="$TMP_DIR/vm-boot-menu.lock"
    LOCK_CONFLICT_RC=99
    PID_FILE="$TMP_DIR/child.pid"
    SELF_SCRIPT="$TMP_DIR/fake-self.sh"
    cat > "$SELF_SCRIPT" <<EOF
#!/usr/bin/env bash
nohup sleep 30 >/dev/null 2>&1 &
echo \$! > "$PID_FILE"
exit 0
EOF
    chmod +x "$SELF_SCRIPT"
    err() { echo "ERR: $1 $2"; }
    eval "$(extract_fn run_locked_subcommand)"
    run_locked_subcommand --profile 1 || { rm -rf "$TMP_DIR"; fail "run_locked_subcommand must succeed"; }
    CHILD_PID="$(cat "$PID_FILE" 2>/dev/null || true)"
    [ -n "$CHILD_PID" ] && kill -0 "$CHILD_PID" 2>/dev/null || { rm -rf "$TMP_DIR"; fail "spawned descendant must still be alive"; }
    if ! flock -n "$LOCK_FILE" true; then
        kill "$CHILD_PID" 2>/dev/null || true
        wait "$CHILD_PID" 2>/dev/null || true
        rm -rf "$TMP_DIR"
        fail "lock must NOT be inherited by long-lived child process"
    fi
    kill "$CHILD_PID" 2>/dev/null || true
    wait "$CHILD_PID" 2>/dev/null || true
    rm -rf "$TMP_DIR"
    ;;

  lock-contention-cli)
    TMP_DIR="$(mktemp -d)"
    TMP_CFG="$TMP_DIR/cfg.json"
    LOCK_FILE="$TMP_DIR/vm-boot-menu.lock"
    cat > "$TMP_CFG" <<'EOF'
{
  "schema_version": "2.1",
  "settings": {
    "timeout": 1,
    "default_profile": "1",
    "webapp_host": "",
    "smt_pairs": ["0,1"]
  },
  "vms": { "100": { "name": "TestVM" } },
  "profiles": [
    { "id": "1", "label": "Test VM", "type": "vm_profile", "vms": [{ "vmid": 100, "cores": 2, "ram_pct": 100, "primary": true }] },
    { "id": "7", "label": "CLI Proxmox", "type": "host_shell" }
  ]
}
EOF
    touch "$LOCK_FILE"
    exec 8>"$LOCK_FILE"
    flock -n 8 || { rm -rf "$TMP_DIR"; fail "failed to acquire holder lock"; }
    rc=0
    out="$(TERM=dumb VM_BOOT_LOCK_FILE="$LOCK_FILE" VM_BOOT_ONLINE_CPUS_OVERRIDE=0-1 bash "$SCRIPT" --config "$TMP_CFG" --profile 1 2>&1 8>&-)" || rc=$?
    exec 8>&-
    rm -rf "$TMP_DIR"
    [ "$rc" -eq 1 ] || fail "must fail fast with exit 1 on lock contention (rc=$rc)"
    assert_contains "E-ENV-06" "$out"
    ;;

  manual-menu-no-lock-and-quit)
    TMP_DIR="$(mktemp -d)"
    TMP_CFG="$TMP_DIR/cfg.json"
    LOCK_FILE="$TMP_DIR/vm-boot-menu.lock"
    FIFO="$TMP_DIR/in.fifo"
    OUT_FILE="$TMP_DIR/out.log"
    cat > "$TMP_CFG" <<'EOF'
{
  "schema_version": "2.1",
  "settings": {
    "timeout": 1,
    "default_profile": "1",
    "webapp_host": "",
    "smt_pairs": ["0,1"]
  },
  "vms": { "100": { "name": "TestVM" } },
  "profiles": [
    { "id": "1", "label": "Test VM", "type": "vm_profile", "vms": [{ "vmid": 100, "cores": 2, "ram_pct": 100, "primary": true }] },
    { "id": "7", "label": "CLI Proxmox", "type": "host_shell" }
  ]
}
EOF
    mkfifo "$FIFO"
    TERM=dumb VM_BOOT_LOCK_FILE="$LOCK_FILE" VM_BOOT_ONLINE_CPUS_OVERRIDE=0-1 \
        bash "$SCRIPT" --config "$TMP_CFG" <"$FIFO" >"$OUT_FILE" 2>&1 &
    MENU_PID=$!
    exec 7>"$FIFO"
    found_prompt=0
    for _ in $(seq 1 60); do
        if [ -f "$OUT_FILE" ] && grep -qF "Esci dal menu" "$OUT_FILE"; then
            found_prompt=1
            break
        fi
        command sleep 0.05
    done
    if [ "$found_prompt" -ne 1 ]; then
        exec 7>&-
        kill "$MENU_PID" 2>/dev/null || true
        wait "$MENU_PID" 2>/dev/null || true
        rm -rf "$TMP_DIR"
        fail "manual menu prompt did not appear"
    fi
    command sleep 0.2
    touch "$LOCK_FILE"
    if ! flock -n "$LOCK_FILE" true; then
        exec 7>&-
        kill "$MENU_PID" 2>/dev/null || true
        wait "$MENU_PID" 2>/dev/null || true
        rm -rf "$TMP_DIR"
        fail "idle manual menu must not hold execution lock"
    fi
    printf 'q\n' >&7
    exec 7>&-
    wait "$MENU_PID" || { rm -rf "$TMP_DIR"; fail "manual menu must exit 0 on q"; }
    out="$(cat "$OUT_FILE")"
    rm -rf "$TMP_DIR"
    assert_contains "Esci dal menu" "$out"
    assert_contains "Uscita dal menu" "$out"
    if grep -qF "Interrogazione Web App" <<< "$out"; then fail "manual menu must skip State-Pull"; fi
    if grep -qF "Tempo scaduto" <<< "$out"; then fail "manual menu must skip boot countdown"; fi
    ;;

  manual-menu-lock-contention-stays-alive)
    TMP_DIR="$(mktemp -d)"
    TMP_CFG="$TMP_DIR/cfg.json"
    LOCK_FILE="$TMP_DIR/vm-boot-menu.lock"
    FIFO="$TMP_DIR/in.fifo"
    OUT_FILE="$TMP_DIR/out.log"
    cat > "$TMP_CFG" <<'EOF'
{
  "schema_version": "2.1",
  "settings": {
    "timeout": 1,
    "default_profile": "1",
    "webapp_host": "",
    "smt_pairs": ["0,1"]
  },
  "vms": { "100": { "name": "TestVM" } },
  "profiles": [
    { "id": "1", "label": "Test VM", "type": "vm_profile", "vms": [{ "vmid": 100, "cores": 2, "ram_pct": 100, "primary": true }] },
    { "id": "7", "label": "CLI Proxmox", "type": "host_shell" }
  ]
}
EOF
    touch "$LOCK_FILE"
    exec 8>"$LOCK_FILE"
    flock -n 8 || { rm -rf "$TMP_DIR"; fail "failed to acquire holder lock"; }
    mkfifo "$FIFO"
    TERM=dumb VM_BOOT_LOCK_FILE="$LOCK_FILE" VM_BOOT_ONLINE_CPUS_OVERRIDE=0-1 \
        bash "$SCRIPT" --config "$TMP_CFG" <"$FIFO" >"$OUT_FILE" 2>&1 8>&- &
    MENU_PID=$!
    exec 7>"$FIFO"
    for _ in $(seq 1 60); do
        if [ -f "$OUT_FILE" ] && grep -qF "Esci dal menu" "$OUT_FILE"; then break; fi
        command sleep 0.05
    done
    command sleep 0.2
    printf '1\n' >&7
    for _ in $(seq 1 60); do
        if [ -f "$OUT_FILE" ] && grep -qF "E-ENV-06" "$OUT_FILE"; then break; fi
        command sleep 0.05
    done
    command sleep 0.1
    printf '\n' >&7
    for _ in $(seq 1 60); do
        if [ -f "$OUT_FILE" ] && [ "$(grep -cF "Esci dal menu" "$OUT_FILE" 2>/dev/null || echo 0)" -ge 2 ]; then break; fi
        command sleep 0.05
    done
    command sleep 0.2
    printf 'q\n' >&7
    exec 7>&-
    rc=0
    wait "$MENU_PID" || rc=$?
    exec 8>&-
    out="$(cat "$OUT_FILE" 2>/dev/null || true)"
    rm -rf "$TMP_DIR"
    [ "$rc" -eq 0 ] || fail "menu must stay alive after E-ENV-06 and exit 0 on q (rc=$rc)"
    assert_contains "E-ENV-06" "$out"
    assert_contains "Uscita dal menu" "$out"
    ;;

  boot-mode-no-q-and-stays-after-timeout)
    TMP_DIR="$(mktemp -d)"
    TMP_CFG="$TMP_DIR/cfg.json"
    LOCK_FILE="$TMP_DIR/vm-boot-menu.lock"
    FIFO="$TMP_DIR/in.fifo"
    OUT_FILE="$TMP_DIR/out.log"
    cat > "$TMP_CFG" <<'EOF'
{
  "schema_version": "2.1",
  "settings": {
    "timeout": 1,
    "default_profile": "1",
    "webapp_host": "",
    "smt_pairs": ["0,1"]
  },
  "vms": { "100": { "name": "TestVM" } },
  "profiles": [
    { "id": "1", "label": "Test VM", "type": "vm_profile", "vms": [{ "vmid": 100, "cores": 2, "ram_pct": 100, "primary": true }] },
    { "id": "7", "label": "CLI Proxmox", "type": "host_shell" }
  ]
}
EOF
    touch "$LOCK_FILE"
    exec 8>"$LOCK_FILE"
    flock -n 8 || { rm -rf "$TMP_DIR"; fail "failed to acquire holder lock"; }
    mkfifo "$FIFO"
    TERM=dumb VM_BOOT_LOCK_FILE="$LOCK_FILE" VM_BOOT_ONLINE_CPUS_OVERRIDE=0-1 \
        bash "$SCRIPT" --config "$TMP_CFG" --boot <"$FIFO" >"$OUT_FILE" 2>&1 8>&- &
    MENU_PID=$!
    exec 7>"$FIFO"
    for _ in $(seq 1 80); do
        if [ -f "$OUT_FILE" ] && grep -qF "E-ENV-06" "$OUT_FILE"; then break; fi
        command sleep 0.05
    done
    command sleep 0.1
    printf '\n' >&7
    for _ in $(seq 1 60); do
        if [ -f "$OUT_FILE" ] && [ "$(grep -cF "PROXMOX SYSTEM BOOT MENU" "$OUT_FILE" 2>/dev/null || echo 0)" -ge 2 ]; then break; fi
        command sleep 0.05
    done
    command sleep 0.2
    printf 'q\n' >&7
    for _ in $(seq 1 60); do
        if [ -f "$OUT_FILE" ] && grep -qF "Opzione 'q' non valida" "$OUT_FILE"; then break; fi
        command sleep 0.05
    done
    exec 7>&-
    rc=0
    wait "$MENU_PID" || rc=$?
    exec 8>&-
    out="$(cat "$OUT_FILE" 2>/dev/null || true)"
    rm -rf "$TMP_DIR"
    [ "$rc" -eq 0 ] || fail "boot menu must exit 0 cleanly on EOF after timeout (rc=$rc)"
    assert_contains "Tempo scaduto" "$out"
    assert_contains "E-ENV-06" "$out"
    if grep -qF "Esci dal menu" <<< "$out"; then fail "boot mode must not display manual q exit"; fi
    assert_contains "Opzione 'q' non valida" "$out"
    ;;

  *)
    echo "Unknown case: $CASE_NAME"
    exit 2
    ;;
esac

echo "PASS: $CASE_NAME"