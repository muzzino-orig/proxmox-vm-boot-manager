#!/usr/bin/env bash
set -uo pipefail

# =========================================================
# Proxmox Dynamic Boot Menu - Functional Skeleton (v2.1)
# External configuration: /usr/local/bin/vm-boot-menu.json
# =========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/vm-boot-menu.json"

DRY_RUN=0
VALIDATE_ONLY=0
LIST_JSON=0
SYNC_ONLY=0
DAEMON_MODE=0
BOOT_MODE=0
CLI_PROFILE=""
START_SINGLE_VM=""
FIRST_RUN=0
SELF_SCRIPT="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]}")"
LOCK_ALREADY_HELD="${VM_BOOT_LOCK_HELD:-0}"
unset VM_BOOT_LOCK_HELD

# Always restore the cursor on exit; clean signal handling
trap 'tput cnorm 2>/dev/null || true' EXIT
trap 'echo ""; exit 130' INT TERM

# =========================================================
# 1. Logging Univoco (Codici Errore / Avviso su stderr)
# =========================================================

err() {
    printf '[%s] ERRORE: %s\n' "$1" "$2" >&2
}

warn() {
    printf '[%s] AVVISO: %s\n' "$1" "$2" >&2
}

usage() {
    cat <<USAGE
Uso: $(basename "$0") [opzioni]
  --config <file>     Usa un file JSON alternativo (default: ${CONFIG_FILE})
  --test, --validate  Verifica sintassi JSON, parametri, RAM/CPU, SMT ed esistenza VM
  --dry-run <id>      Simula il profilo <id> mostrando i comandi senza eseguirli
  --profile <id>      Esegue direttamente il profilo <id> senza menu interattivo
  --start-vm <vmid>   Avvia una singola VM QEMU previa verifica non distruttiva dei conflitti hardware
  --daemon            Avvia il demone in background (Long-Polling outbound) per i comandi live Web App
  --boot              Modalità avvio su tty1 (Push-Sync, State-Pull remoto e countdown profilo default)
  --list-json         Esporta i profili risolti (RAM GiB/MiB e affinity) in JSON
  --sync              Pubblica in modo sincrono i profili risolti alla Web App ed esce
  -h, --help          Mostra questo aiuto
USAGE
}

# =========================================================
# 2. CLI Argument Parsing
# =========================================================

while [ $# -gt 0 ]; do
    case "$1" in
        --config)
            if [ $# -lt 2 ] || [ -z "$2" ]; then
                err "E-CLI-01" "Percorso file mancante dopo --config."
                exit 1
            fi
            CONFIG_FILE="$2"
            shift 2
            ;;
        --test|--validate)
            VALIDATE_ONLY=1
            shift
            ;;
        --dry-run)
            if [ $# -lt 2 ] || [ -z "$2" ]; then
                err "E-CLI-01" "ID profilo mancante dopo --dry-run."
                exit 1
            fi
            DRY_RUN=1
            CLI_PROFILE="$2"
            shift 2
            ;;
        --profile)
            if [ $# -lt 2 ] || [ -z "$2" ]; then
                err "E-CLI-01" "ID profilo mancante dopo --profile."
                exit 1
            fi
            CLI_PROFILE="$2"
            shift 2
            ;;
        --start-vm)
            if [ $# -lt 2 ] || [[ ! "${2:-}" =~ ^[1-9][0-9]*$ ]]; then
                err "E-CLI-01" "VMID numerico valido mancante dopo --start-vm."
                exit 1
            fi
            START_SINGLE_VM="$2"
            shift 2
            ;;
        --daemon)
            DAEMON_MODE=1
            shift
            ;;
        --boot)
            BOOT_MODE=1
            FIRST_RUN=1
            shift
            ;;
        --list-json)
            LIST_JSON=1
            shift
            ;;
        --sync)
            SYNC_ONLY=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            err "E-CLI-01" "Opzione sconosciuta: '$1'."
            usage >&2
            exit 1
            ;;
    esac
done

# =========================================================
# 3. Pure Bash Utilities for CPU / SMT Lists
# =========================================================

# Expands a CPU list like "1-3,9,11-12" into an ordered array.
# Return: 0=ok, 1=invalid syntax, 2=duplicated thread within the same list
expand_cpu_list_into() {
    local spec="$1"
    local -n _out_arr="$2"
    _out_arr=()

    [ -z "$spec" ] && return 1

    local -a parts=()
    local -a present=()
    local part start end i
    IFS=',' read -ra parts <<< "$spec"
    for part in "${parts[@]}"; do
        if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            start="${BASH_REMATCH[1]}"
            end="${BASH_REMATCH[2]}"
            [ "$start" -gt "$end" ] && return 1
            for (( i=start; i<=end; i++ )); do
                [ -n "${present[$i]:-}" ] && return 2
                present[$i]=1
            done
        elif [[ "$part" =~ ^[0-9]+$ ]]; then
            [ -n "${present[$part]:-}" ] && return 2
            present[$part]=1
        else
            return 1
        fi
    done

    _out_arr=("${!present[@]}")
    [ "${#_out_arr[@]}" -gt 0 ] || return 1
    return 0
}

# Compresses a list of CPU IDs into compact range notation (e.g. "1-7,9-15") in pure Bash
compress_cpu_list() {
    local -a present=()
    local n
    for n in "$@"; do
        [[ "$n" =~ ^[0-9]+$ ]] && present[$n]=1
    done

    local -a sorted=("${!present[@]}")
    local count=${#sorted[@]}
    [ "$count" -eq 0 ] && return 0

    local result=""
    local r_start="${sorted[0]}"
    local r_end="${sorted[0]}"
    local idx
    for (( idx=1; idx<count; idx++ )); do
        if [ "${sorted[$idx]}" -eq $((r_end + 1)) ]; then
            r_end="${sorted[$idx]}"
        else
            if [ "$r_start" -eq "$r_end" ]; then
                result+="${result:+,}${r_start}"
            else
                result+="${result:+,}${r_start}-${r_end}"
            fi
            r_start="${sorted[$idx]}"
            r_end="${sorted[$idx]}"
        fi
    done
    if [ "$r_start" -eq "$r_end" ]; then
        result+="${result:+,}${r_start}"
    else
        result+="${result:+,}${r_start}-${r_end}"
    fi
    printf '%s\n' "$result"
}

is_nonneg_int() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

is_pos_int() {
    [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

# =========================================================
# 4. Prerequisite Checks & Configuration Loading (3 jq calls)
# =========================================================

if ! command -v jq >/dev/null 2>&1; then
    err "E-ENV-01" "'jq' non installato. Esegui: apt-get update && apt-get install -y jq"
    exit 1
fi

if [ ! -r "$CONFIG_FILE" ]; then
    err "E-CFG-01" "File di configurazione non trovato o non leggibile: $CONFIG_FILE"
    exit 1
fi

# --- Host online CPU detection ---
declare -A HOST_ONLINE_CPUS=()
HOST_CPU_CHECK_AVAILABLE=0
HOST_ONLINE_SPEC=""
# VM_BOOT_ONLINE_CPUS_OVERRIDE lets a production-shaped configuration be validated on
# any machine (dev box, CI runner) without touching /sys. Example:
#   VM_BOOT_ONLINE_CPUS_OVERRIDE=0-15 vm-boot-menu.sh --config vm-boot-menu.json.example --test
if [ -n "${VM_BOOT_ONLINE_CPUS_OVERRIDE:-}" ]; then
    HOST_ONLINE_SPEC=$(printf '%s' "$VM_BOOT_ONLINE_CPUS_OVERRIDE" | tr -d '[:space:]')
elif [ -r /sys/devices/system/cpu/online ]; then
    HOST_ONLINE_SPEC=$(tr -d '[:space:]' < /sys/devices/system/cpu/online)
    HOST_ONLINE_ARR=()
    if expand_cpu_list_into "$HOST_ONLINE_SPEC" HOST_ONLINE_ARR; then
        HOST_CPU_CHECK_AVAILABLE=1
        for _c in "${HOST_ONLINE_ARR[@]}"; do
            HOST_ONLINE_CPUS[$_c]=1
        done
    fi
fi

# --- Global variables populated from config (safe defaults on root parse failure) ---
TIMEOUT=15
DEFAULT_PROFILE="1"
# An empty webapp_host cleanly disables the remote State-Pull probe and the Push-Sync
WEBAPP_HOST=""
WEBAPP_PORT=3000
WEBAPP_ENDPOINT="/api/proxmox/boot-profile?consume=true"
WEBAPP_SYNC_ENDPOINT="/api/proxmox/boot-profiles/sync"
WEBAPP_SYNC_TOKEN=""
HOOKSCRIPT=""
RAM_FALLBACK_GIB=58
SHUTDOWN_TIMEOUT=60
VFIO_SETTLE_SEC=3
MULTI_VM_DELAY=4
DEFAULT_VGA="virtio"
DEFAULT_GPU_SLOT="hostpci0"
GPU_CONFIG=""
DEFAULT_BT_SLOT="usb0"
USB_BT_CONFIG=""
# Empty bluetooth usb_id is allowed; it is only required when a profile sets bluetooth=true
BT_USB_ID=""

SMT_PAIRS=()
declare -A SMT_THREAD_TO_PAIR=()
declare -a SMT_PAIR_THREADS=()
declare -a SMT_PAIR_SIZES=()

CATALOG_VMS=()
declare -A VM_GPU_SLOT=()
declare -A VM_BT_SLOT=()
declare -A VM_IN_CATALOG=()
declare -A VM_NAME=()

PROFILE_IDS=()
declare -A PROFILE_EXISTS=()
declare -A PROFILE_LABEL=()
declare -A PROFILE_TYPE=()
declare -A PROFILE_HOST_BT=()
declare -A PROFILE_VMS_RAW=()
declare -A PROFILE_VMS_STATUS=()

CONFIG_LOAD_ERRORS=0
CONFIG_LOAD_WARNINGS=0
US=$'\x1f'

record_cfg_err() {
    err "$1" "$2"
    CONFIG_LOAD_ERRORS=$((CONFIG_LOAD_ERRORS + 1))
}

# Warnings never fail the validation run.
record_cfg_warn() {
    warn "$1" "$2"
    CONFIG_LOAD_WARNINGS=$((CONFIG_LOAD_WARNINGS + 1))
}

load_configuration() {
    # 1) Validate JSON syntax and root structure (jq call #1)
    local root_check
    if ! root_check=$(jq -r '
        if type != "object" then "NOT_OBJECT"
        elif (.settings != null and (.settings | type) != "object") then "BAD_SETTINGS"
        elif (.hardware != null and (.hardware | type) != "object") then "BAD_HARDWARE"
        elif (.hardware.gpu != null and (.hardware.gpu | type) != "object") then "BAD_HARDWARE"
        elif (.hardware.bluetooth != null and (.hardware.bluetooth | type) != "object") then "BAD_HARDWARE"
        elif (.vms != null and (.vms | type) != "object") then "BAD_VMS"
        elif ((.profiles | type) != "array" or (.profiles | length) == 0) then "BAD_PROFILES"
        elif (.settings.smt_pairs != null and (.settings.smt_pairs | type) != "array") then "BAD_SMT"
        elif (.schema_version != null and (.schema_version | type) != "string") then "BAD_SCHEMA_VERSION"
        elif (.schema_version != null and .schema_version != "2.1") then "BAD_SCHEMA_VERSION"
        else "OK"
        end
    ' "$CONFIG_FILE" 2>&1); then
        record_cfg_err "E-CFG-02" "Sintassi JSON non valida in $CONFIG_FILE: $root_check"
        return 1
    fi

    case "$root_check" in
        NOT_OBJECT)   record_cfg_err "E-CFG-02" "La radice di $CONFIG_FILE deve essere un oggetto JSON."; return 1 ;;
        BAD_SETTINGS) record_cfg_err "E-CFG-03" "La sezione 'settings' deve essere un oggetto JSON."; return 1 ;;
        BAD_HARDWARE) record_cfg_err "E-CFG-03" "La sezione 'hardware' (e gpu/bluetooth) deve essere un oggetto JSON."; return 1 ;;
        BAD_VMS)      record_cfg_err "E-CFG-05" "La sezione 'vms' deve essere un oggetto JSON."; return 1 ;;
        BAD_PROFILES) record_cfg_err "E-CFG-04" "La sezione 'profiles' deve essere un array non vuoto."; return 1 ;;
        BAD_SMT)      record_cfg_err "E-CPU-01" "'settings.smt_pairs' deve essere un array JSON."; return 1 ;;
        BAD_SCHEMA_VERSION) record_cfg_err "E-CFG-12" "'schema_version' deve essere la stringa '2.1' (contratto boot-profile v2.1)."; return 1 ;;
    esac

    # 2) Extract settings + hardware + smt_pairs + VM catalog (jq call #2)
    local raw_settings
    if ! raw_settings=$(jq -r '
        def fmt_int($v; $def):
            if $v == null then ($def | tostring)
            elif (($v | type) == "number" and ($v == ($v | floor))) then ($v | tostring)
            else "__BAD_INT__"
            end;
        def fmt_str($v; $def):
            if $v == null then $def
            elif ($v | type) == "string" then (if $v == "" then "__EMPTY__" else $v end)
            else "__BAD_STR__"
            end;
        def fmt_str_opt($v):
            if $v == null then ""
            elif ($v | type) == "string" then $v
            else "__BAD_STR__"
            end;
        (
            [
                "SCALAR",
                fmt_int(.settings.timeout; 15),
                (if .settings.default_profile == null then "1"
                 elif ((.settings.default_profile | type) == "string" and .settings.default_profile != "") or ((.settings.default_profile | type) == "number" and (.settings.default_profile == (.settings.default_profile | floor)))
                 then (.settings.default_profile | tostring)
                 else "__BAD_STR__" end),
                fmt_str_opt(.settings.webapp_host),
                fmt_int(.settings.webapp_port; 3000),
                fmt_str(.settings.webapp_endpoint; "/api/proxmox/boot-profile?consume=true"),
                fmt_str(.settings.webapp_sync_endpoint; "/api/proxmox/boot-profiles/sync"),
                fmt_str_opt(.settings.webapp_sync_token),
                fmt_str_opt(.settings.hookscript),
                fmt_int(.settings.ram_fallback_gib; 58),
                fmt_int(.settings.shutdown_timeout_sec; 60),
                fmt_int(.settings.vfio_settle_sec; 3),
                fmt_int(.settings.multi_vm_delay_sec; 4),
                fmt_str(.settings.default_virtual_vga; "virtio"),
                fmt_str(.hardware.gpu.default_slot; "hostpci0"),
                (if .hardware.gpu.config == null then "__EMPTY__" elif (.hardware.gpu.config | type) == "string" then (if .hardware.gpu.config == "" then "__EMPTY__" else .hardware.gpu.config end) else "__BAD_STR__" end),
                fmt_str(.hardware.bluetooth.default_slot; "usb0"),
                (if .hardware.bluetooth.config == null then "__EMPTY__" elif (.hardware.bluetooth.config | type) == "string" then (if .hardware.bluetooth.config == "" then "__EMPTY__" else .hardware.bluetooth.config end) else "__BAD_STR__" end),
                fmt_str_opt(.hardware.bluetooth.usb_id)
            ] | join("\u001f")
        ),
        (
            (.settings.smt_pairs // [])[] | [
                "SMT",
                (if type == "string" then . else "__BAD_STR__" end)
            ] | join("\u001f")
        ),
        (
            (.vms // {}) | to_entries | sort_by(try (.key | tonumber) catch 999999999)[] |
            if (.value | type) != "object" then
                ["VM", .key, "BAD_OBJ", "-", "-", "-"]
            else
                [
                    "VM",
                    .key,
                    "OK",
                    (if .value.name == null then "-" elif (.value.name | type) == "string" and (.value.name | length) > 0 then .value.name else "__BAD__" end),
                    (if .value.gpu_slot == null then "-" elif (.value.gpu_slot | type) == "string" and .value.gpu_slot != "" then .value.gpu_slot else "__BAD__" end),
                    (if .value.bt_slot == null then "-" elif (.value.bt_slot | type) == "string" and .value.bt_slot != "" then .value.bt_slot else "__BAD__" end)
                ]
            end | join("\u001f")
        )
    ' "$CONFIG_FILE" 2>&1); then
        record_cfg_err "E-CFG-02" "Errore parsing settings/vms con jq: $raw_settings"
        return 1
    fi
    local settings_lines=()
    mapfile -t settings_lines <<< "$raw_settings"

    local line kind f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 f13 f14 f15 f16 f17 f18
    local -a raw_vm_lines=()
    for line in "${settings_lines[@]}"; do
        [ -z "$line" ] && continue
        IFS="$US" read -r kind f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 f13 f14 f15 f16 f17 f18 <<< "$line"
        case "$kind" in
            SCALAR)
                TIMEOUT="$f1"
                DEFAULT_PROFILE="$f2"
                WEBAPP_HOST="$f3"
                WEBAPP_PORT="$f4"
                WEBAPP_ENDPOINT="$f5"
                WEBAPP_SYNC_ENDPOINT="$f6"
                WEBAPP_SYNC_TOKEN="$f7"
                HOOKSCRIPT="$f8"
                RAM_FALLBACK_GIB="$f9"
                SHUTDOWN_TIMEOUT="$f10"
                VFIO_SETTLE_SEC="$f11"
                MULTI_VM_DELAY="$f12"
                DEFAULT_VGA="$f13"
                DEFAULT_GPU_SLOT="$f14"
                GPU_CONFIG="$f15"
                DEFAULT_BT_SLOT="$f16"
                USB_BT_CONFIG="$f17"
                BT_USB_ID="$f18"
                ;;
            SMT)
                SMT_PAIRS+=("$f1")
                ;;
            VM)
                raw_vm_lines+=("$line")
                ;;
        esac
    done

    # Validate settings & hardware types and ranges
    if ! is_nonneg_int "$TIMEOUT"; then
        record_cfg_err "E-CFG-03" "'settings.timeout' deve essere un intero >= 0 (trovato: '$TIMEOUT')."
        TIMEOUT=15
    fi
    if [ "$DEFAULT_PROFILE" = "__BAD_STR__" ] || [ -z "$DEFAULT_PROFILE" ]; then
        record_cfg_err "E-CFG-03" "'settings.default_profile' non valido."
    fi
    if [ "$WEBAPP_HOST" = "__BAD_STR__" ]; then
        record_cfg_err "E-CFG-03" "'settings.webapp_host' deve essere una stringa (vuota per disabilitare il remote)."
        WEBAPP_HOST=""
    fi
    if ! is_pos_int "$WEBAPP_PORT" || [ "$WEBAPP_PORT" -gt 65535 ]; then
        record_cfg_err "E-CFG-03" "'settings.webapp_port' deve essere un intero tra 1 e 65535 (trovato: '$WEBAPP_PORT')."
    fi
    if [ "$WEBAPP_ENDPOINT" = "__BAD_STR__" ] || [ "$WEBAPP_ENDPOINT" = "__EMPTY__" ]; then
        record_cfg_err "E-CFG-03" "'settings.webapp_endpoint' deve essere una stringa non vuota."
    fi
    if [ "$WEBAPP_SYNC_ENDPOINT" = "__BAD_STR__" ] || [ "$WEBAPP_SYNC_ENDPOINT" = "__EMPTY__" ]; then
        record_cfg_err "E-CFG-03" "'settings.webapp_sync_endpoint' deve essere una stringa non vuota."
        WEBAPP_SYNC_ENDPOINT="/api/proxmox/boot-profiles/sync"
    fi
    if [ "$WEBAPP_SYNC_TOKEN" = "__BAD_STR__" ]; then
        record_cfg_err "E-CFG-03" "'settings.webapp_sync_token' deve essere una stringa (vuota per disabilitare l'autenticazione)."
        WEBAPP_SYNC_TOKEN=""
    fi
    if [ "$HOOKSCRIPT" = "__BAD_STR__" ]; then
        record_cfg_err "E-CFG-03" "'settings.hookscript' deve essere una stringa (vuota per non configurarlo)."
        HOOKSCRIPT=""
    fi
    if ! is_pos_int "$RAM_FALLBACK_GIB"; then
        record_cfg_err "E-CFG-03" "'settings.ram_fallback_gib' deve essere un intero >= 1 (trovato: '$RAM_FALLBACK_GIB')."
        RAM_FALLBACK_GIB=58
    fi
    if ! is_pos_int "$SHUTDOWN_TIMEOUT"; then
        record_cfg_err "E-CFG-03" "'settings.shutdown_timeout_sec' deve essere un intero >= 1 (trovato: '$SHUTDOWN_TIMEOUT')."
    fi
    if ! is_nonneg_int "$VFIO_SETTLE_SEC"; then
        record_cfg_err "E-CFG-03" "'settings.vfio_settle_sec' deve essere un intero >= 0 (trovato: '$VFIO_SETTLE_SEC')."
    fi
    if ! is_nonneg_int "$MULTI_VM_DELAY"; then
        record_cfg_err "E-CFG-03" "'settings.multi_vm_delay_sec' deve essere un intero >= 0 (trovato: '$MULTI_VM_DELAY')."
    fi
    if [ "$DEFAULT_VGA" = "__BAD_STR__" ] || [ "$DEFAULT_VGA" = "__EMPTY__" ]; then
        record_cfg_err "E-CFG-03" "'settings.default_virtual_vga' deve essere una stringa non vuota."
    fi
    if [ "$DEFAULT_GPU_SLOT" = "__BAD_STR__" ] || [ "$DEFAULT_GPU_SLOT" = "__EMPTY__" ]; then
        record_cfg_err "E-CFG-03" "'hardware.gpu.default_slot' deve essere una stringa non vuota."
    fi
    if [ "$GPU_CONFIG" = "__BAD_STR__" ]; then
        record_cfg_err "E-CFG-03" "'hardware.gpu.config' deve essere una stringa."
        GPU_CONFIG=""
    elif [ "$GPU_CONFIG" = "__EMPTY__" ]; then
        GPU_CONFIG=""
    fi
    if [ "$DEFAULT_BT_SLOT" = "__BAD_STR__" ] || [ "$DEFAULT_BT_SLOT" = "__EMPTY__" ]; then
        record_cfg_err "E-CFG-03" "'hardware.bluetooth.default_slot' deve essere una stringa non vuota."
    fi
    if [ "$USB_BT_CONFIG" = "__BAD_STR__" ]; then
        record_cfg_err "E-CFG-03" "'hardware.bluetooth.config' deve essere una stringa."
        USB_BT_CONFIG=""
    elif [ "$USB_BT_CONFIG" = "__EMPTY__" ]; then
        USB_BT_CONFIG=""
    fi
    if [ "$BT_USB_ID" = "__BAD_STR__" ]; then
        record_cfg_err "E-CFG-03" "'hardware.bluetooth.usb_id' deve essere una stringa."
        BT_USB_ID=""
    elif [ -n "$BT_USB_ID" ] && [[ ! "$BT_USB_ID" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]]; then
        record_cfg_err "E-CFG-03" "'hardware.bluetooth.usb_id' deve essere nel formato VID:PID esadecimale (es. '1234:5678', trovato: '$BT_USB_ID')."
        BT_USB_ID=""
    elif [ -n "$BT_USB_ID" ]; then
        BT_USB_ID="${BT_USB_ID,,}"
    fi

    # Validate settings.smt_pairs (syntax, duplicates, host online CPUs)
    if [ "${#SMT_PAIRS[@]}" -eq 0 ]; then
        record_cfg_err "E-CPU-01" "'settings.smt_pairs' è vuoto o mancante."
    else
        local p_idx=0 pair rc t
        local -a p_threads=()
        for pair in "${SMT_PAIRS[@]}"; do
            if [ "$pair" = "__BAD_STR__" ] || [ -z "$pair" ]; then
                record_cfg_err "E-CPU-01" "Voce #$((p_idx + 1)) in 'settings.smt_pairs' non è una stringa valida."
                p_idx=$((p_idx + 1))
                continue
            fi
            expand_cpu_list_into "$pair" p_threads
            rc=$?
            if [ "$rc" -eq 1 ]; then
                record_cfg_err "E-CPU-01" "Sintassi non valida in 'settings.smt_pairs[$p_idx]': '$pair'."
                p_idx=$((p_idx + 1))
                continue
            elif [ "$rc" -eq 2 ]; then
                record_cfg_err "E-CPU-02" "Thread duplicato dentro 'settings.smt_pairs[$p_idx]': '$pair'."
                p_idx=$((p_idx + 1))
                continue
            fi

            for t in "${p_threads[@]}"; do
                if [ -n "${SMT_THREAD_TO_PAIR[$t]:-}" ]; then
                    record_cfg_err "E-CPU-02" "Thread CPU $t duplicato in 'settings.smt_pairs' (presente sia in coppia #${SMT_THREAD_TO_PAIR[$t]} sia in #$p_idx '$pair')."
                else
                    SMT_THREAD_TO_PAIR[$t]="$p_idx"
                fi
                if [ "$HOST_CPU_CHECK_AVAILABLE" -eq 1 ] && [ -z "${HOST_ONLINE_CPUS[$t]:-}" ]; then
                    # Non blocking: the JSON declares the production topology, which may
                    # differ from the machine currently running the validation.
                    record_cfg_warn "W-CPU-02" "Thread CPU $t in 'settings.smt_pairs[$p_idx]' non esiste tra le CPU online di questo host (${HOST_ONLINE_SPEC})."
                fi
            done
            SMT_PAIR_THREADS[$p_idx]="${p_threads[*]}"
            SMT_PAIR_SIZES[$p_idx]="${#p_threads[@]}"
            p_idx=$((p_idx + 1))
        done
    fi

    # Build the VM catalog
    local vk vstat vname vgpu vbt
    for line in "${raw_vm_lines[@]}"; do
        IFS="$US" read -r _ vk vstat vname vgpu vbt <<< "$line"
        if ! is_pos_int "$vk"; then
            record_cfg_err "E-CFG-05" "Chiave VM non numerica nel catalogo 'vms': '$vk'."
            continue
        fi
        if [ "$vstat" != "OK" ]; then
            record_cfg_err "E-CFG-05" "Voce 'vms.$vk' deve essere un oggetto JSON."
            continue
        fi
        if [ "$vname" = "__BAD__" ]; then
            record_cfg_err "E-CFG-05" "'vms.$vk.name' deve essere una stringa non vuota."
            vname="-"
        fi
        if [ "$vgpu" = "__BAD__" ]; then
            record_cfg_err "E-CFG-05" "'vms.$vk.gpu_slot' deve essere una stringa non vuota."
            vgpu="-"
        fi
        if [ "$vbt" = "__BAD__" ]; then
            record_cfg_err "E-CFG-05" "'vms.$vk.bt_slot' deve essere una stringa non vuota."
            vbt="-"
        fi
        CATALOG_VMS+=("$vk")
        VM_IN_CATALOG[$vk]=1
        VM_NAME[$vk]=$([ "$vname" = "-" ] && echo "VM $vk" || echo "$vname")
        VM_GPU_SLOT[$vk]=$([ "$vgpu" = "-" ] && echo "$DEFAULT_GPU_SLOT" || echo "$vgpu")
        VM_BT_SLOT[$vk]=$([ "$vbt" = "-" ] && echo "$DEFAULT_BT_SLOT" || echo "$vbt")
    done

    # 3) Load profiles and their VMs (jq call #3, last step of the bootstrap)
    local raw_profs
    if ! raw_profs=$(jq -r '
        def check_int($v; $opt):
            if $v == null then (if $opt then "NULL" else "MISSING" end)
            elif (($v | type) == "number" and ($v == ($v | floor))) then ("INT:" + ($v | tostring))
            else ("BAD:" + ($v | type))
            end;
        def check_bool($v):
            if $v == null then "NULL"
            elif ($v | type) == "boolean" then ("BOOL:" + ($v | tostring))
            else ("BAD:" + ($v | type))
            end;
        def check_opt_str($v):
            if $v == null then "NULL"
            elif ($v | type) == "string" then (if $v == "" then "NULL" else ("STR:" + $v) end)
            else ("BAD:" + ($v | type))
            end;
        .profiles | to_entries[] | .key as $pi | .value as $p |
        if ($p | type) != "object" then
            ["P", ($pi | tostring), "BAD_OBJ", "-", "-", "-", "-", "-"] | join("\u001f")
        else
            (
                if $p.id == null then "MISSING"
                elif (($p.id | type) == "string" or (($p.id | type) == "number" and ($p.id == ($p.id | floor)))) then ($p.id | tostring)
                else "BAD_TYPE"
                end
            ) as $pid |
            (
                [
                    "P",
                    ($pi | tostring),
                    "OK",
                    $pid,
                    (if ($p.label | type) == "string" and ($p.label | length) > 0 then $p.label else "__BAD__" end),
                    (if ($p.type | type) == "string" then $p.type else "__BAD__" end),
                    (if $p.vms == null then "MISSING" elif ($p.vms | type) != "array" then "NOT_ARRAY" elif ($p.vms | length) == 0 then "EMPTY" else "OK" end),
                    check_bool($p.bluetooth)
                ] | join("\u001f")
            ),
            (
                if ($p.vms | type) == "array" then
                    ($p.vms | to_entries[] | .key as $vi | .value as $v |
                        if ($v | type) != "object" then
                            ["V", ($pi | tostring), $pid, ($vi | tostring), "BAD_OBJ", "-", "-", "-", "-", "-", "-", "-", "-", "-"] | join("\u001f")
                        else
                            [
                                "V",
                                ($pi | tostring),
                                $pid,
                                ($vi | tostring),
                                "OK",
                                check_int($v.vmid; false),
                                check_int($v.cores; false),
                                check_int($v.ram_pct; false),
                                check_int($v.min_gb; true),
                                check_bool($v.gpu),
                                check_bool($v.bluetooth),
                                check_opt_str($v.vga),
                                check_bool($v.primary),
                                check_opt_str($v.affinity)
                            ] | join("\u001f")
                        end
                    )
                else empty
                end
            )
        end
    ' "$CONFIG_FILE" 2>&1); then
        record_cfg_err "E-CFG-02" "Errore parsing profiles con jq: $raw_profs"
        return 1
    fi
    local prof_lines=()
    mapfile -t prof_lines <<< "$raw_profs"

    local -A idx_to_valid_pid=()
    local pi pstat pid plabel ptype pvms_st pbt host_bt
    local vi vobj f_vmid f_cores f_pct f_min f_gpu f_bt f_vga f_prim f_aff
    for line in "${prof_lines[@]}"; do
        [ -z "$line" ] && continue
        IFS="$US" read -r kind _ <<< "$line"
        if [ "$kind" = "P" ]; then
            IFS="$US" read -r _ pi pstat pid plabel ptype pvms_st pbt <<< "$line"
            if [ "$pstat" != "OK" ]; then
                record_cfg_err "E-CFG-06" "Profilo all'indice [$pi] non è un oggetto JSON."
                continue
            fi
            if [ "$pid" = "MISSING" ] || [ "$pid" = "BAD_TYPE" ] || [ -z "$pid" ] || [[ "$pid" =~ [[:space:]] ]]; then
                record_cfg_err "E-CFG-06" "Profilo [$pi]: 'id' mancante, non valido o contenente spazi ('$pid')."
                continue
            fi
            if [ -n "${PROFILE_EXISTS[$pid]:-}" ]; then
                record_cfg_err "E-CFG-07" "ID profilo duplicato in 'profiles': '$pid' (indice [$pi])."
                continue
            fi
            if [ "$plabel" = "__BAD__" ]; then
                record_cfg_err "E-CFG-06" "Profilo '$pid': 'label' mancante o non è una stringa non vuota."
            fi
            case "$ptype" in
                vm_profile|host_gui|host_shell|shutdown_all) ;;
                *)
                    record_cfg_err "E-CFG-08" "Profilo '$pid': 'type' non supportato ('$ptype'). Valori ammessi: vm_profile, host_gui, host_shell, shutdown_all."
                    ;;
            esac

            host_bt="false"
            if [ "$pbt" = "NULL" ]; then
                host_bt="false"
            elif [[ "$pbt" == BOOL:* ]]; then
                host_bt="${pbt#BOOL:}"
            else
                record_cfg_err "E-CFG-11" "Profilo '$pid': 'bluetooth' deve essere booleano true/false ($pbt)."
            fi

            PROFILE_IDS+=("$pid")
            PROFILE_EXISTS[$pid]=1
            PROFILE_LABEL[$pid]="$plabel"
            PROFILE_TYPE[$pid]="$ptype"
            PROFILE_HOST_BT[$pid]="$host_bt"
            PROFILE_VMS_STATUS[$pid]="$pvms_st"
            PROFILE_VMS_RAW[$pid]=""
            idx_to_valid_pid[$pi]="$pid"
        elif [ "$kind" = "V" ]; then
            IFS="$US" read -r _ pi pid vi vobj f_vmid f_cores f_pct f_min f_gpu f_bt f_vga f_prim f_aff <<< "$line"
            [ -z "${idx_to_valid_pid[$pi]:-}" ] && continue
            local rec="${vi}${US}${vobj}${US}${f_vmid}${US}${f_cores}${US}${f_pct}${US}${f_min}${US}${f_gpu}${US}${f_bt}${US}${f_vga}${US}${f_prim}${US}${f_aff}"
            if [ -z "${PROFILE_VMS_RAW[$pid]}" ]; then
                PROFILE_VMS_RAW[$pid]="$rec"
            else
                PROFILE_VMS_RAW[$pid]+=$'\n'"$rec"
            fi
        fi
    done

    if [ "${#PROFILE_IDS[@]}" -eq 0 ]; then
        record_cfg_err "E-CFG-04" "Nessun profilo valido caricato da $CONFIG_FILE."
    fi

    if [ -z "${PROFILE_EXISTS[$DEFAULT_PROFILE]:-}" ]; then
        record_cfg_err "E-CFG-09" "'settings.default_profile' ('$DEFAULT_PROFILE') non corrisponde ad alcun profilo definito."
    fi

    [ "$CONFIG_LOAD_ERRORS" -eq 0 ]
}

# =========================================================
# 5. Dynamic RAM Pool Auto-Detection & Bluetooth Guard
# =========================================================

RAM_POOL_GIB=0
RAM_POOL_MIB=0
RAM_POOL_SOURCE=""

detect_ram_pool() {
    local hp_total hp_size_kb total_gib
    hp_total=$(awk '/^HugePages_Total:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
    hp_size_kb=$(awk '/^Hugepagesize:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)

    if is_pos_int "$hp_total" && is_pos_int "$hp_size_kb"; then
        total_gib=$(( (hp_total * hp_size_kb) / 1048576 ))
        if [ "$total_gib" -gt 0 ]; then
            RAM_POOL_GIB="$total_gib"
            RAM_POOL_MIB=$((total_gib * 1024))
            RAM_POOL_SOURCE="HugePages (/proc/meminfo)"
            return 0
        fi
    fi

    RAM_POOL_GIB="$RAM_FALLBACK_GIB"
    RAM_POOL_MIB=$((RAM_FALLBACK_GIB * 1024))
    RAM_POOL_SOURCE="fallback JSON (HugePages_Total=0)"
    return 0
}

get_free_hugepages_gib() {
    local hp_free hp_size_kb
    hp_free=$(awk '/^HugePages_Free:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
    hp_size_kb=$(awk '/^Hugepagesize:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
    if is_nonneg_int "$hp_free" && is_pos_int "$hp_size_kb"; then
        echo $(( (hp_free * hp_size_kb) / 1048576 ))
    else
        echo -1
    fi
}

get_vm_slot() {
    local vmid="$1"
    local kind="$2"
    if [ "$kind" = "gpu" ]; then
        echo "${VM_GPU_SLOT[$vmid]:-$DEFAULT_GPU_SLOT}"
    else
        echo "${VM_BT_SLOT[$vmid]:-$DEFAULT_BT_SLOT}"
    fi
}

BT_BUSY_VMID=""
BT_BUSY_VMNAME=""
BT_HOST_REASON=""

find_usb_sysfs_dir() {
    local target_vid="${BT_USB_ID%%:*}"
    local target_pid="${BT_USB_ID##*:}"
    local d vid pid
    for d in /sys/bus/usb/devices/*; do
        [ -r "$d/idVendor" ] && [ -r "$d/idProduct" ] || continue
        vid=$(tr -d '[:space:]' < "$d/idVendor" | tr 'A-F' 'a-f')
        pid=$(tr -d '[:space:]' < "$d/idProduct" | tr 'A-F' 'a-f')
        if [ "$vid" = "$target_vid" ] && [ "$pid" = "$target_pid" ]; then
            printf '%s\n' "$d"
            return 0
        fi
    done
    return 1
}

get_usb_bound_driver() {
    local dev_dir="$1"
    local dev_name iface drv
    local found_btusb=0
    local first_drv=""
    dev_name="$(basename "$dev_dir")"
    for iface in "${dev_dir}/${dev_name}:"*; do
        [ -L "$iface/driver" ] || continue
        drv="$(basename "$(readlink -f "$iface/driver")")"
        if [ "$drv" = "usbfs" ]; then
            echo "usbfs"
            return 0
        fi
        [ "$drv" = "btusb" ] && found_btusb=1
        [ -z "$first_drv" ] && first_drv="$drv"
    done
    if [ "$found_btusb" -eq 1 ]; then
        echo "btusb"
    else
        echo "$first_drv"
    fi
}

# Returns 0 if the BT dongle is currently allocated to a running VM
find_running_vm_using_bt() {
    BT_BUSY_VMID=""
    BT_BUSY_VMNAME=""

    if command -v qm >/dev/null 2>&1; then
        local running_vms vmid cfg
        running_vms=$(qm list 2>/dev/null | awk '$3 == "running" {print $1}')
        for vmid in $running_vms; do
            cfg=$(qm config "$vmid" 2>/dev/null || true)
            if awk -v cfg="$USB_BT_CONFIG" -v usbid="$BT_USB_ID" '
                BEGIN { low_id = tolower(usbid); found = 0 }
                /^usb[0-9]+:/ {
                    if ((cfg != "" && index($0, cfg) > 0) || index(tolower($0), "host=" low_id) > 0) {
                        found = 1
                        exit 0
                    }
                }
                END { exit (found ? 0 : 1) }
            ' <<< "$cfg"; then
                BT_BUSY_VMID="$vmid"
                BT_BUSY_VMNAME=$(awk '/^name:/ {print $2; exit}' <<< "$cfg")
                BT_BUSY_VMNAME="${BT_BUSY_VMNAME:-SenzaNome}"
                return 0
            fi
        done
    fi

    local usb_dir drv
    if usb_dir=$(find_usb_sysfs_dir); then
        drv=$(get_usb_bound_driver "$usb_dir")
        if [ "$drv" = "usbfs" ]; then
            BT_BUSY_VMID="processo esterno"
            BT_BUSY_VMNAME="driver usbfs attivo su ${BT_USB_ID}"
            return 0
        fi
    fi

    return 1
}

# Returns 0 if the BT dongle is currently in use on the Proxmox host
is_bt_in_use_by_host() {
    BT_HOST_REASON=""

    if systemctl is-active --quiet bluetooth.service 2>/dev/null; then
        BT_HOST_REASON="servizio bluetooth.service attivo sull'host"
        return 0
    fi

    local usb_dir drv
    if usb_dir=$(find_usb_sysfs_dir); then
        drv=$(get_usb_bound_driver "$usb_dir")
        if [ "$drv" = "btusb" ]; then
            BT_HOST_REASON="dongle ${BT_USB_ID} agganciato al driver btusb sull'host"
            return 0
        fi
    fi

    return 1
}

# =========================================================
# 6. VM Profile Resolution & Validation (RAM Option A + Rigid SMT)
# =========================================================

RESOLVE_ERR_CODE=""
RESOLVE_ERR_MSG=""
RESOLVE_WARNINGS=()
P_VMIDS=()
P_CORES=()
P_AFFINITIES=()
P_RAM_PCTS=()
P_RAM_GIBS=()
P_RAM_MIBS=()
P_GPUS=()
P_BTS=()
P_VGAS=()
P_TOTAL_GIB=0
P_USES_BT=0
P_USES_GPU=0

set_resolve_err() {
    RESOLVE_ERR_CODE="$1"
    RESOLVE_ERR_MSG="$2"
    return 1
}

resolve_vm_profile() {
    local pid="$1"
    RESOLVE_ERR_CODE=""
    RESOLVE_ERR_MSG=""
    RESOLVE_WARNINGS=()
    P_VMIDS=()
    P_CORES=()
    P_AFFINITIES=()
    P_RAM_PCTS=()
    P_RAM_GIBS=()
    P_RAM_MIBS=()
    P_GPUS=()
    P_BTS=()
    P_VGAS=()
    P_TOTAL_GIB=0
    P_USES_BT=0
    P_USES_GPU=0

    local vms_st="${PROFILE_VMS_STATUS[$pid]:-MISSING}"
    if [ "$vms_st" != "OK" ]; then
        set_resolve_err "E-CFG-10" "Profilo '$pid': campo 'vms' mancante, vuoto o non è un array ($vms_st)."
        return 1
    fi

    local raw="${PROFILE_VMS_RAW[$pid]}"
    local -a min_floors=()
    local -a manual_aff=()
    local -a lines=()
    mapfile -t lines <<< "$raw"

    local sum_pct=0
    local sum_min_floors=0
    local gpu_count=0
    local bt_count=0
    local primary_idx=-1
    local max_pct=-1
    local max_pct_idx=0
    local first_gpu_idx=-1
    local last_non_gpu_idx=-1
    local -A seen_vms=()

    local idx=0 line vi vobj f_vmid f_cores f_pct f_min f_gpu f_bt f_vga f_prim f_aff
    local vmid cores pct min_gb gpu bt vga prim aff
    for line in "${lines[@]}"; do
        [ -z "$line" ] && continue
        IFS="$US" read -r vi vobj f_vmid f_cores f_pct f_min f_gpu f_bt f_vga f_prim f_aff <<< "$line"

        if [ "$vobj" != "OK" ]; then
            set_resolve_err "E-CFG-10" "Profilo '$pid', vms[$vi]: elemento non è un oggetto JSON."
            return 1
        fi

        if [[ "$f_vmid" != INT:* ]]; then
            set_resolve_err "E-CFG-11" "Profilo '$pid', vms[$vi]: 'vmid' obbligatorio e deve essere intero ($f_vmid)."
            return 1
        fi
        vmid="${f_vmid#INT:}"
        if ! is_pos_int "$vmid"; then
            set_resolve_err "E-CFG-10" "Profilo '$pid', vms[$vi]: 'vmid' deve essere > 0 (trovato: $vmid)."
            return 1
        fi
        if [ -n "${seen_vms[$vmid]:-}" ]; then
            set_resolve_err "E-CFG-10" "Profilo '$pid': VM $vmid duplicata nello stesso profilo."
            return 1
        fi
        seen_vms[$vmid]=1
        if [ -z "${VM_IN_CATALOG[$vmid]:-}" ]; then
            RESOLVE_WARNINGS+=("W-CFG-01|VM $vmid non è registrata nel catalogo 'vms' (verranno usati gli slot di default).")
        fi

        if [[ "$f_cores" != INT:* ]]; then
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'cores' obbligatorio e deve essere intero ($f_cores)."
            return 1
        fi
        cores="${f_cores#INT:}"
        if ! is_pos_int "$cores"; then
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'cores' deve essere >= 1 (trovato: $cores)."
            return 1
        fi

        if [[ "$f_pct" != INT:* ]]; then
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'ram_pct' obbligatorio e deve essere intero ($f_pct)."
            return 1
        fi
        pct="${f_pct#INT:}"
        if ! is_pos_int "$pct" || [ "$pct" -gt 100 ]; then
            set_resolve_err "E-RAM-01" "Profilo '$pid', VM $vmid: 'ram_pct' deve essere tra 1 e 100 (trovato: $pct)."
            return 1
        fi

        if [ "$f_min" = "NULL" ]; then
            min_gb=1
        elif [[ "$f_min" == INT:* ]]; then
            min_gb="${f_min#INT:}"
            if ! is_pos_int "$min_gb"; then
                set_resolve_err "E-RAM-01" "Profilo '$pid', VM $vmid: 'min_gb' deve essere >= 1 (trovato: $min_gb)."
                return 1
            fi
        else
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'min_gb' deve essere un intero ($f_min)."
            return 1
        fi

        if [ "$f_gpu" = "NULL" ]; then
            gpu="false"
        elif [[ "$f_gpu" == BOOL:* ]]; then
            gpu="${f_gpu#BOOL:}"
        else
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'gpu' deve essere booleano true/false ($f_gpu)."
            return 1
        fi

        if [ "$f_bt" = "NULL" ]; then
            bt="false"
        elif [[ "$f_bt" == BOOL:* ]]; then
            bt="${f_bt#BOOL:}"
        else
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'bluetooth' deve essere booleano true/false ($f_bt)."
            return 1
        fi

        if [ "$f_vga" = "NULL" ]; then
            vga=""
        elif [[ "$f_vga" == STR:* ]]; then
            vga="${f_vga#STR:}"
        else
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'vga' deve essere una stringa ($f_vga)."
            return 1
        fi

        if [ "$f_prim" = "NULL" ]; then
            prim="false"
        elif [[ "$f_prim" == BOOL:* ]]; then
            prim="${f_prim#BOOL:}"
        else
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'primary' deve essere booleano true/false ($f_prim)."
            return 1
        fi

        if [ "$f_aff" = "NULL" ]; then
            aff=""
        elif [[ "$f_aff" == STR:* ]]; then
            aff="${f_aff#STR:}"
        else
            set_resolve_err "E-CFG-11" "Profilo '$pid', VM $vmid: 'affinity' deve essere una stringa ($f_aff)."
            return 1
        fi

        sum_pct=$((sum_pct + pct))
        sum_min_floors=$((sum_min_floors + min_gb))
        if [ "$gpu" = "true" ]; then
            gpu_count=$((gpu_count + 1))
            [ "$first_gpu_idx" -eq -1 ] && first_gpu_idx="$idx"
            vga="none"
        else
            last_non_gpu_idx="$idx"
            [ -z "$vga" ] && vga="$DEFAULT_VGA"
        fi
        [ "$bt" = "true" ] && bt_count=$((bt_count + 1))

        if [ "$prim" = "true" ] && [ "$primary_idx" -eq -1 ]; then
            primary_idx="$idx"
        fi
        if [ "$pct" -gt "$max_pct" ]; then
            max_pct="$pct"
            max_pct_idx="$idx"
        fi

        P_VMIDS+=("$vmid")
        P_CORES+=("$cores")
        P_RAM_PCTS+=("$pct")
        min_floors+=("$min_gb")
        P_GPUS+=("$gpu")
        P_BTS+=("$bt")
        P_VGAS+=("$vga")
        manual_aff+=("$aff")
        P_AFFINITIES+=("")
        idx=$((idx + 1))
    done

    local vm_count=${#P_VMIDS[@]}
    [ "$bt_count" -gt 0 ] && P_USES_BT=1
    [ "$gpu_count" -gt 0 ] && P_USES_GPU=1

    # --- Exclusive hardware checks ---
    if [ "$gpu_count" -gt 1 ]; then
        set_resolve_err "E-HW-01" "Profilo '$pid': conflitto GPU (massimo 1 VM può avere gpu=true, trovate $gpu_count)."
        return 1
    fi
    if [ "$bt_count" -gt 1 ]; then
        set_resolve_err "E-HW-02" "Profilo '$pid': conflitto Bluetooth (massimo 1 VM può avere bluetooth=true, trovate $bt_count)."
        return 1
    fi
    if [ "$gpu_count" -eq 1 ] && [ -z "$GPU_CONFIG" ]; then
        set_resolve_err "E-HW-03" "Profilo '$pid': richiede gpu=true ma 'hardware.gpu.config' è vuoto nel JSON."
        return 1
    fi
    if [ "$bt_count" -eq 1 ] && [ -z "$USB_BT_CONFIG" ]; then
        set_resolve_err "E-HW-03" "Profilo '$pid': richiede bluetooth=true ma 'hardware.bluetooth.config' è vuoto nel JSON."
        return 1
    fi
    if [ "$P_USES_BT" -eq 1 ] && [ -z "$BT_USB_ID" ]; then
        set_resolve_err "E-HW-08" "Profilo '$pid': richiede bluetooth=true ma 'hardware.bluetooth.usb_id' è vuoto nel JSON."
        return 1
    fi
    if [ "$vm_count" -gt 1 ] && [ "$first_gpu_idx" -ne -1 ] && [ "$last_non_gpu_idx" -gt "$first_gpu_idx" ]; then
        RESOLVE_WARNINGS+=("W-HW-01|Profilo '$pid': la VM con GPU (${P_VMIDS[$first_gpu_idx]}) è elencata prima di una VM senza GPU; consigliato avviare la VM con GPU per ultima.")
    fi

    # --- RAM calculation (Option A) ---
    if [ "$sum_pct" -gt 100 ]; then
        set_resolve_err "E-RAM-02" "Profilo '$pid': somma ram_pct = ${sum_pct}% (superiore al 100%)."
        return 1
    fi
    if [ "$sum_min_floors" -gt "$RAM_POOL_GIB" ]; then
        set_resolve_err "E-RAM-03" "Profilo '$pid': somma dei min_gb (${sum_min_floors}GiB) supera il pool HugePages (${RAM_POOL_GIB}GiB)."
        return 1
    fi

    [ "$primary_idx" -eq -1 ] && primary_idx="$max_pct_idx"

    local current_sum=0 i g
    for (( i=0; i<vm_count; i++ )); do
        g=$(( (RAM_POOL_GIB * P_RAM_PCTS[i] + 50) / 100 ))
        [ "$g" -lt "${min_floors[i]}" ] && g="${min_floors[i]}"
        P_RAM_GIBS[$i]="$g"
        current_sum=$((current_sum + g))
    done

    if [ "$sum_pct" -eq 100 ]; then
        local diff=$((RAM_POOL_GIB - current_sum))
        if [ "$diff" -gt 0 ]; then
            P_RAM_GIBS[$primary_idx]=$(( P_RAM_GIBS[primary_idx] + diff ))
        elif [ "$diff" -lt 0 ]; then
            while [ "$diff" -lt 0 ]; do
                local pick=-1 best_slack=0 slack
                for (( i=0; i<vm_count; i++ )); do
                    [ "$i" -eq "$primary_idx" ] && continue
                    slack=$(( P_RAM_GIBS[i] - min_floors[i] ))
                    if [ "$slack" -gt "$best_slack" ]; then
                        best_slack="$slack"
                        pick="$i"
                    fi
                done
                if [ "$pick" -eq -1 ]; then
                    slack=$(( P_RAM_GIBS[primary_idx] - min_floors[primary_idx] ))
                    if [ "$slack" -gt 0 ]; then
                        pick="$primary_idx"
                    else
                        set_resolve_err "E-RAM-04" "Profilo '$pid': impossibile allocare ${RAM_POOL_GIB}GiB rispettando i vincoli min_gb."
                        return 1
                    fi
                fi
                P_RAM_GIBS[$pick]=$(( P_RAM_GIBS[pick] - 1 ))
                diff=$((diff + 1))
            done
        fi
    else
        # Option A (sum_pct < 100%): min_gb draws from the free pool without trimming other VMs;
        # a blocking error only occurs when the effective sum exceeds the real pool.
        if [ "$current_sum" -gt "$RAM_POOL_GIB" ]; then
            set_resolve_err "E-RAM-04" "Profilo '$pid': RAM richiesta con min_gb (${current_sum}GiB) supera il pool HugePages (${RAM_POOL_GIB}GiB)."
            return 1
        fi
    fi

    P_TOTAL_GIB=0
    for (( i=0; i<vm_count; i++ )); do
        P_TOTAL_GIB=$((P_TOTAL_GIB + P_RAM_GIBS[i]))
        P_RAM_MIBS[$i]=$(( P_RAM_GIBS[i] * 1024 ))
    done
    if [ "$P_TOTAL_GIB" -gt "$RAM_POOL_GIB" ]; then
        set_resolve_err "E-RAM-04" "Profilo '$pid': RAM totale (${P_TOTAL_GIB}GiB) supera il pool HugePages (${RAM_POOL_GIB}GiB)."
        return 1
    fi

    # --- CPU calculation / automatic SMT pair assignment (SMT split blocked) ---
    local -A thread_owner=()
    local -A pair_owner=()
    local -a expanded=()
    local rc t p_idx owner_vm

    # Pass 1: manual affinity overrides
    for (( i=0; i<vm_count; i++ )); do
        if [ -n "${manual_aff[i]}" ]; then
            expand_cpu_list_into "${manual_aff[i]}" expanded
            rc=$?
            if [ "$rc" -ne 0 ]; then
                set_resolve_err "E-CPU-04" "Profilo '$pid', VM ${P_VMIDS[i]}: sintassi affinity non valida o thread duplicati ('${manual_aff[i]}')."
                return 1
            fi
            if [ "${#expanded[@]}" -ne "${P_CORES[i]}" ]; then
                set_resolve_err "E-CPU-04" "Profilo '$pid', VM ${P_VMIDS[i]}: affinity '${manual_aff[i]}' contiene ${#expanded[@]} thread ma cores=${P_CORES[i]}."
                return 1
            fi
            for t in "${expanded[@]}"; do
                if [ "$HOST_CPU_CHECK_AVAILABLE" -eq 1 ] && [ -z "${HOST_ONLINE_CPUS[$t]:-}" ]; then
                    set_resolve_err "E-CPU-03" "Profilo '$pid', VM ${P_VMIDS[i]}: thread CPU $t in affinity non esiste sulle CPU online dell'host (${HOST_ONLINE_SPEC})."
                    return 1
                fi
                if [ -n "${thread_owner[$t]:-}" ]; then
                    set_resolve_err "E-CPU-06" "Profilo '$pid': thread CPU $t assegnato sia a VM ${thread_owner[$t]} sia a VM ${P_VMIDS[i]}."
                    return 1
                fi
                thread_owner[$t]="${P_VMIDS[i]}"
                if [ -n "${SMT_THREAD_TO_PAIR[$t]:-}" ]; then
                    p_idx="${SMT_THREAD_TO_PAIR[$t]}"
                    owner_vm="${pair_owner[$p_idx]:-}"
                    if [ -n "$owner_vm" ] && [ "$owner_vm" != "${P_VMIDS[i]}" ]; then
                        set_resolve_err "E-CPU-05" "Profilo '$pid': split coppia SMT '${SMT_PAIRS[$p_idx]}' vietato tra VM ${owner_vm} e VM ${P_VMIDS[i]}."
                        return 1
                    fi
                    pair_owner[$p_idx]="${P_VMIDS[i]}"
                fi
            done
            P_AFFINITIES[$i]=$(compress_cpu_list "${expanded[@]}")
        fi
    done

    # Pass 2: automatic assignment from completely free SMT pairs (never split across VMs)
    local total_pairs=${#SMT_PAIRS[@]}
    local needed pair_sz
    local -a assigned=()
    local -a p_thr=()
    for (( i=0; i<vm_count; i++ )); do
        [ -n "${P_AFFINITIES[i]}" ] && continue
        needed="${P_CORES[i]}"
        assigned=()

        # 2a) Consume only completely free and intact SMT pairs
        for (( p_idx=0; p_idx<total_pairs; p_idx++ )); do
            [ "$needed" -eq 0 ] && break
            [ -n "${pair_owner[$p_idx]:-}" ] && continue
            pair_sz="${SMT_PAIR_SIZES[$p_idx]}"
            if [ "$pair_sz" -le "$needed" ]; then
                read -ra p_thr <<< "${SMT_PAIR_THREADS[$p_idx]}"
                for t in "${p_thr[@]}"; do
                    assigned+=("$t")
                    thread_owner[$t]="${P_VMIDS[i]}"
                done
                pair_owner[$p_idx]="${P_VMIDS[i]}"
                needed=$((needed - pair_sz))
            fi
        done

        # 2b) If a single odd thread remains, use a COMPLETELY free pair and lock it to the current VM only
        if [ "$needed" -gt 0 ]; then
            for (( p_idx=0; p_idx<total_pairs; p_idx++ )); do
                [ "$needed" -eq 0 ] && break
                [ -n "${pair_owner[$p_idx]:-}" ] && continue
                read -ra p_thr <<< "${SMT_PAIR_THREADS[$p_idx]}"
                local taken=0
                for t in "${p_thr[@]}"; do
                    [ "$needed" -eq 0 ] && break
                    assigned+=("$t")
                    thread_owner[$t]="${P_VMIDS[i]}"
                    needed=$((needed - 1))
                    taken=$((taken + 1))
                done
                pair_owner[$p_idx]="${P_VMIDS[i]}"
                if [ "$taken" -lt "${#p_thr[@]}" ]; then
                    RESOLVE_WARNINGS+=("W-CPU-01|Profilo '$pid', VM ${P_VMIDS[i]}: cores=${P_CORES[i]} (dispari) lascia inutilizzato il thread gemello della coppia SMT '${SMT_PAIRS[$p_idx]}' per evitare split SMT.")
                fi
            done
        fi

        if [ "$needed" -gt 0 ]; then
            local split_candidates=0
            for (( p_idx=0; p_idx<total_pairs; p_idx++ )); do
                owner_vm="${pair_owner[$p_idx]:-}"
                if [ -n "$owner_vm" ] && [ "$owner_vm" != "${P_VMIDS[i]}" ]; then
                    read -ra p_thr <<< "${SMT_PAIR_THREADS[$p_idx]}"
                    for t in "${p_thr[@]}"; do
                        [ -z "${thread_owner[$t]:-}" ] && split_candidates=$((split_candidates + 1))
                    done
                fi
            done
            if [ "$split_candidates" -ge "$needed" ]; then
                set_resolve_err "E-CPU-05" "Profilo '$pid', VM ${P_VMIDS[i]}: impossibile assegnare ${P_CORES[i]} core senza spezzare una coppia SMT con un'altra VM (usa numeri pari di cores o riduci l'allocazione)."
            else
                set_resolve_err "E-CPU-06" "Profilo '$pid', VM ${P_VMIDS[i]}: thread CPU insufficienti in 'settings.smt_pairs' (mancano $needed thread su coppie libere)."
            fi
            return 1
        fi

        P_AFFINITIES[$i]=$(compress_cpu_list "${assigned[@]}")
    done

    return 0
}

# =========================================================
# 7. Proxmox Command Execution (with Dry-Run support)
# =========================================================

require_proxmox_runtime() {
    if [ "$DRY_RUN" -eq 1 ]; then
        return 0
    fi
    if [ "$EUID" -ne 0 ]; then
        err "E-ENV-02" "Permessi root richiesti per gestire VM e servizi Proxmox."
        return 1
    fi
    if ! command -v qm >/dev/null 2>&1; then
        err "E-ENV-03" "Comando 'qm' non trovato su questo sistema."
        return 1
    fi
    return 0
}

run_cmd() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '[DRY-RUN] '
        printf '%q ' "$@"
        echo ""
        return 0
    fi
    "$@"
}

# Anti-concurrency lock: serializes mutating operations (--profile, --start-vm,
# and interactive profile execution) using `flock -n -o` (`--close`), which
# closes the lock FD before exec'ing the child so long-lived descendants
# (e.g. QEMU/KVM, swtpm) can never inherit the lock after the orchestrator exits.
# Read-only modes (--test/--list-json/--sync) and idle interactive menus never hold it.
LOCK_FILE="${VM_BOOT_LOCK_FILE:-/run/vm-boot-menu.lock}"
LOCK_CONFLICT_RC=99

run_locked_subcommand() {
    if ! touch "$LOCK_FILE" 2>/dev/null; then
        err "E-ENV-05" "Impossibile creare il lock file $LOCK_FILE."
        return 1
    fi

    local rc=0
    VM_BOOT_LOCK_HELD=1 flock -n -o -E "$LOCK_CONFLICT_RC" "$LOCK_FILE" \
        bash "$SELF_SCRIPT" --config "$CONFIG_FILE" "$@" || rc=$?
    if [ "$rc" -eq "$LOCK_CONFLICT_RC" ]; then
        err "E-ENV-06" "Un'altra operazione di vm-boot-menu.sh è già in corso ($LOCK_FILE). Riprova tra qualche secondo."
        return 1
    fi
    return "$rc"
}

execute_profile_locked() {
    local pid="$1"
    if [ "$DRY_RUN" -eq 1 ] || [ "$LOCK_ALREADY_HELD" = "1" ]; then
        execute_profile "$pid"
        return $?
    fi
    if ! command -v flock >/dev/null 2>&1; then
        warn "W-ENV-03" "'flock' non disponibile: protezione anti-concorrenza saltata."
        execute_profile "$pid"
        return $?
    fi
    run_locked_subcommand --profile "$pid"
}

avvia_singola_vm_locked() {
    local vmid="$1"
    if [ "$DRY_RUN" -eq 1 ] || [ "$LOCK_ALREADY_HELD" = "1" ]; then
        avvia_singola_vm "$vmid"
        return $?
    fi
    if ! command -v flock >/dev/null 2>&1; then
        warn "W-ENV-03" "'flock' non disponibile: protezione anti-concorrenza saltata."
        avvia_singola_vm "$vmid"
        return $?
    fi
    run_locked_subcommand --start-vm "$vmid"
}

spegni_tutte_le_vm() {
    require_proxmox_runtime || return 1

    echo "=========================================="
    echo "  Controllo VM attive in corso..."
    echo "=========================================="

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[DRY-RUN] Arresto preventivo delle eventuali VM attive (timeout ${SHUTDOWN_TIMEOUT}s + pausa VFIO ${VFIO_SETTLE_SEC}s)."
        echo ""
        return 0
    fi

    local running_vms
    running_vms=$(qm list | awk '$3 == "running" {print $1}')

    if [ -z "$running_vms" ]; then
        echo "Nessuna macchina virtuale attiva al momento."
    else
        local vmid name count st
        for vmid in $running_vms; do
            name=$(qm config "$vmid" 2>/dev/null | awk '/^name:/ {print $2}')
            echo "-> Invio segnale soft-off (ACPI/Agent) a VM $vmid (${name:-SenzaNome})..."
            if ! qm shutdown "$vmid"; then
                err "E-PVE-02" "qm shutdown fallito su VM $vmid (possibile lock attivo). Tentativo di arresto forzato..."
                if ! qm stop "$vmid"; then
                    err "E-PVE-03" "qm stop fallito su VM $vmid. Cambio profilo annullato."
                    return 1
                fi
                sleep 3
            else
                echo -n "-> Attesa rilascio risorse (HugePages, GSP GPU e BT) da parte della VM $vmid "
                count=0
                while [ "$(qm status "$vmid" 2>/dev/null | awk '{print $2}')" != "stopped" ]; do
                    sleep 1
                    echo -n "."
                    count=$((count + 1))
                    if [ "$count" -ge "$SHUTDOWN_TIMEOUT" ]; then
                        echo -e "\n[!] Timeout di ${SHUTDOWN_TIMEOUT}s superato. Il Guest non risponde all'ACPI."
                        echo "-> Esecuzione arresto forzato (qm stop)..."
                        if ! qm stop "$vmid"; then
                            err "E-PVE-03" "qm stop fallito su VM $vmid dopo timeout."
                            return 1
                        fi
                        sleep 3
                        break
                    fi
                done
                echo ""
            fi

            st=$(qm status "$vmid" 2>/dev/null | awk '{print $2}')
            if [ "$st" != "stopped" ]; then
                err "E-PVE-03" "VM $vmid risulta ancora in stato '${st:-sconosciuto}' dopo lo spegnimento. Operazione annullata."
                return 1
            fi
            echo "-> VM $vmid spenta correttamente."
        done
        if [ "$VFIO_SETTLE_SEC" -gt 0 ]; then
            echo "-> Pausa di assestamento driver PCI/VFIO (${VFIO_SETTLE_SEC}s)..."
            sleep "$VFIO_SETTLE_SEC"
        fi
    fi
    echo ""
    return 0
}

assicura_vm_spente() {
    if [ "$DRY_RUN" -eq 1 ]; then
        spegni_tutte_le_vm
        return $?
    fi
    require_proxmox_runtime || return 1
    local running_vms
    running_vms=$(qm list | awk '$3 == "running" {print $1}')
    if [ -n "$running_vms" ]; then
        echo ">> Rilevate VM attive (${running_vms//$'\n'/ }). Arresto preventivo prima del cambio profilo..."
        spegni_tutte_le_vm || return 1
    fi
    return 0
}

rimuovi_hardware() {
    local vmid="$1"
    local slot="$2"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[DRY-RUN] qm set $vmid -delete $slot (solo se lo slot è presente nella config di VM $vmid)"
        return 0
    fi
    if ! qm status "$vmid" >/dev/null 2>&1; then
        return 0
    fi
    if qm config "$vmid" 2>/dev/null | grep -q "^${slot}:"; then
        echo "   - Rimozione ${slot} da VM ${vmid}..."
        if ! qm set "$vmid" -delete "$slot" >/dev/null; then
            err "E-HW-04" "Impossibile rimuovere lo slot '${slot}' da VM ${vmid}."
            return 1
        fi
    fi
    return 0
}

ferma_gui_host() {
    if [ "$DRY_RUN" -eq 1 ]; then
        if systemctl is-active --quiet lightdm 2>/dev/null; then
            echo "[DRY-RUN] systemctl stop lightdm"
        fi
        return 0
    fi
    if systemctl is-active --quiet lightdm 2>/dev/null; then
        echo ">> Arresto GUI Linux sull'host (lightdm)..."
        if ! systemctl stop lightdm; then
            err "E-PVE-06" "Impossibile arrestare lightdm.service sull'host."
            return 1
        fi
        if [ "$VFIO_SETTLE_SEC" -gt 0 ]; then
            sleep "$VFIO_SETTLE_SEC"
        fi
    fi
    return 0
}

disattiva_bt_host() {
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[DRY-RUN] bluetoothctl power off && systemctl stop bluetooth.service && modprobe -r btusb"
        return 0
    fi

    echo ">> Rilascio Bluetooth (${BT_USB_ID}) dall'host Proxmox..."
    if command -v bluetoothctl >/dev/null 2>&1; then
        bluetoothctl power off >/dev/null 2>&1 || true
    fi
    if systemctl is-active --quiet bluetooth.service 2>/dev/null; then
        systemctl stop bluetooth.service || true
    fi
    modprobe -r btusb 2>/dev/null || true

    local usb_dir dev_name iface
    if usb_dir=$(find_usb_sysfs_dir); then
        if [ "$(get_usb_bound_driver "$usb_dir")" = "btusb" ]; then
            dev_name="$(basename "$usb_dir")"
            for iface in "${usb_dir}/${dev_name}:"*; do
                [ -e "$iface" ] || continue
                if [ -w /sys/bus/usb/drivers/btusb/unbind ]; then
                    printf '%s' "$(basename "$iface")" > /sys/bus/usb/drivers/btusb/unbind 2>/dev/null || true
                fi
            done
            sleep 0.5
        fi
    fi

    if is_bt_in_use_by_host; then
        err "E-HW-06" "Bluetooth (${BT_USB_ID}) ancora occupato sull'host (${BT_HOST_REASON}) dopo il tentativo di rilascio."
        return 1
    fi
    return 0
}

avvia_profilo_vm() {
    local pid="$1"
    local label="${PROFILE_LABEL[$pid]}"

    # 1. Pre-flight validation BEFORE shutting down any VM or host service
    if ! resolve_vm_profile "$pid"; then
        err "$RESOLVE_ERR_CODE" "$RESOLVE_ERR_MSG"
        return 1
    fi

    require_proxmox_runtime || return 1

    local i vmid vm_count=${#P_VMIDS[@]}
    if [ "$DRY_RUN" -eq 0 ]; then
        for (( i=0; i<vm_count; i++ )); do
            vmid="${P_VMIDS[i]}"
            if ! qm status "$vmid" >/dev/null 2>&1; then
                err "E-PVE-01" "La VM $vmid richiesta dal profilo '$pid' ($label) non esiste su questo nodo."
                return 1
            fi
        done
    fi

    # 1b. Live teardown of conflicting host GUI / host Bluetooth when required
    if [ "$P_USES_GPU" -eq 1 ]; then
        ferma_gui_host || return 1
    fi
    if [ "$P_USES_BT" -eq 1 ]; then
        if is_bt_in_use_by_host; then
            disattiva_bt_host || return 1
        elif [ "$DRY_RUN" -eq 1 ]; then
            echo "[DRY-RUN] Controllo guardia Bluetooth host (${BT_USB_ID}): libero."
        fi
    fi

    # 2. Shut down currently active VMs
    assicura_vm_spente || return 1

    # 3. Verify HugePages are actually free after the VM shutdown
    if [ "$DRY_RUN" -eq 0 ] && [[ "$RAM_POOL_SOURCE" == HugePages* ]]; then
        local free_hp_gib
        free_hp_gib=$(get_free_hugepages_gib)
        if [ "$free_hp_gib" -ge 0 ] && [ "$free_hp_gib" -lt "$P_TOTAL_GIB" ]; then
            err "E-RAM-05" "HugePages libere insufficienti: disponibili ${free_hp_gib}GiB, richieste ${P_TOTAL_GIB}GiB dal profilo '$pid'."
            return 1
        fi
    fi

    # 4. Automatic GPU and BT release in deterministic numeric order
    local -A keeps_gpu=()
    local -A keeps_bt=()
    local -a present_vms=()

    for vmid in "${CATALOG_VMS[@]}"; do
        present_vms[$vmid]=1
    done
    for (( i=0; i<vm_count; i++ )); do
        vmid="${P_VMIDS[i]}"
        present_vms[$vmid]=1
        [ "${P_GPUS[i]}" = "true" ] && keeps_gpu[$vmid]=1
        [ "${P_BTS[i]}" = "true" ] && keeps_bt[$vmid]=1
    done

    echo ">> Allineamento risorse hardware esclusive (GPU / Bluetooth)..."
    local -a sorted_vms=("${!present_vms[@]}")
    for vmid in "${sorted_vms[@]}"; do
        if [ -z "${keeps_gpu[$vmid]:-}" ]; then
            rimuovi_hardware "$vmid" "$(get_vm_slot "$vmid" "gpu")" || return 1
        fi
        if [ -z "${keeps_bt[$vmid]:-}" ]; then
            rimuovi_hardware "$vmid" "$(get_vm_slot "$vmid" "bt")" || return 1
        fi
    done

    # 5. Apply the qm set configuration to every VM of the profile
    local gpu_slot bt_slot hw_desc
    for (( i=0; i<vm_count; i++ )); do
        vmid="${P_VMIDS[i]}"
        hw_desc=""
        [ "${P_GPUS[i]}" = "true" ] && hw_desc+="GPU + "
        [ "${P_BTS[i]}" = "true" ] && hw_desc+="BT + "
        [ "${P_GPUS[i]}" != "true" ] && hw_desc+="VGA:${P_VGAS[i]} + "

        local smt_phys smt_threads smt_arg cur_args clean_args new_args
        if [ "${P_CORES[i]}" -ge 2 ] && [ $((P_CORES[i] % 2)) -eq 0 ]; then
            smt_phys=$((P_CORES[i] / 2))
            smt_threads=2
        else
            smt_phys="${P_CORES[i]}"
            smt_threads=1
        fi
        smt_arg="-smp ${P_CORES[i]},sockets=1,cores=${smt_phys},threads=${smt_threads},maxcpus=${P_CORES[i]}"
        cur_args=""
        if [ -f "/etc/pve/qemu-server/${vmid}.conf" ]; then
            cur_args=$(awk '/^\[/{exit} /^args:[[:space:]]*/{sub(/^args:[[:space:]]*/, ""); print; exit}' "/etc/pve/qemu-server/${vmid}.conf")
        fi
        clean_args=$(printf '%s' "$cur_args" | sed -E 's/(^|[[:space:]])-smp[[:space:]]+[^[:space:]]+//g; s/^[[:space:]]+//; s/[[:space:]]+$//')
        new_args="${clean_args:+${clean_args} }${smt_arg}"

        echo ">> Configurazione VM $vmid (${hw_desc}${smt_phys}C/${smt_threads}T=${P_CORES[i]} vCPU [${P_AFFINITIES[i]}] + ${P_RAM_GIBS[i]}GB [${P_RAM_PCTS[i]}%])..."

        local -a cmd=(qm set "$vmid" -cores "${P_CORES[i]}" -affinity "${P_AFFINITIES[i]}" -memory "${P_RAM_MIBS[i]}" -vga "${P_VGAS[i]}" -args "$new_args")
        if [ -n "$HOOKSCRIPT" ]; then
            cmd+=(-hookscript "$HOOKSCRIPT")
        fi
        if [ "${P_GPUS[i]}" = "true" ]; then
            gpu_slot=$(get_vm_slot "$vmid" "gpu")
            cmd+=("-${gpu_slot}" "$GPU_CONFIG")
        fi
        if [ "${P_BTS[i]}" = "true" ]; then
            bt_slot=$(get_vm_slot "$vmid" "bt")
            cmd+=("-${bt_slot}" "$USB_BT_CONFIG")
        fi

        if ! run_cmd "${cmd[@]}"; then
            err "E-PVE-04" "Configurazione 'qm set' fallita su VM $vmid. Avvio annullato."
            return 1
        fi
    done

    # 6. Sequential VM startup with partial-state tracking
    local -a started_vms=()
    for (( i=0; i<vm_count; i++ )); do
        vmid="${P_VMIDS[i]}"
        if [ "$i" -gt 0 ] && [ "$MULTI_VM_DELAY" -gt 0 ]; then
            echo ">> Attesa di ${MULTI_VM_DELAY}s per assestamento bus PCIe e driver VFIO..."
            [ "$DRY_RUN" -eq 0 ] && sleep "$MULTI_VM_DELAY"
        fi

        echo ">> Avvio VM $vmid..."
        if ! run_cmd qm start "$vmid"; then
            err "E-PVE-05" "Avvio 'qm start $vmid' fallito."
            if [ "${#started_vms[@]}" -gt 0 ]; then
                warn "W-PVE-02" "Avvio parziale: le seguenti VM del profilo sono già avviate: ${started_vms[*]}."
            fi
            return 1
        fi
        started_vms+=("$vmid")
    done

    return 0
}

attiva_bt_host() {
    local usb_dir drv
    if ! usb_dir=$(find_usb_sysfs_dir); then
        err "E-HW-07" "Dongle Bluetooth (${BT_USB_ID}) non rilevato sul bus USB dell'host. Avvio annullato."
        return 1
    fi

    if ! systemctl cat bluetooth.service >/dev/null 2>&1; then
        err "E-ENV-04" "Servizio 'bluetooth.service' non trovato (pacchetto 'bluez' non installato). Esegui: apt-get update && apt-get install -y bluez && systemctl disable --now bluetooth"
        return 1
    fi

    echo ">> Attivazione driver btusb e servizio Bluetooth sull'host (${BT_USB_ID})..."
    if ! modprobe btusb; then
        err "E-PVE-07" "Impossibile caricare il modulo kernel 'btusb'."
        return 1
    fi

    # If btusb was blacklisted at boot, force a re-bind of the already-enumerated dongle
    drv=$(get_usb_bound_driver "$usb_dir")
    if [ "$drv" != "btusb" ] && [ -w "$usb_dir/authorized" ]; then
        echo 0 > "$usb_dir/authorized" 2>/dev/null || true
        sleep 0.5
        echo 1 > "$usb_dir/authorized" 2>/dev/null || true
        # Bounded retry (up to 6 attempts) waiting for the btusb driver to re-bind.
        for ((attempt = 0; attempt < 6; attempt++)); do
            drv=$(get_usb_bound_driver "$usb_dir")
            [ "$drv" = "btusb" ] && break
            sleep 0.5
        done
    fi

    if ! systemctl start bluetooth.service; then
        err "E-PVE-07" "Avvio di bluetooth.service fallito."
        return 1
    fi

    if command -v bluetoothctl >/dev/null 2>&1; then
        bluetoothctl power on >/dev/null 2>&1 || true
    fi
    return 0
}

avvia_gui_host() {
    local pid="$1"
    local label="${PROFILE_LABEL[$pid]}"
    local need_bt="${PROFILE_HOST_BT[$pid]:-false}"

    if [ "$DRY_RUN" -eq 0 ] && [ "$EUID" -ne 0 ]; then
        err "E-ENV-02" "Permessi root richiesti per avviare lightdm."
        return 1
    fi

    if [ "$need_bt" = "true" ] && [ -z "$BT_USB_ID" ]; then
        err "E-HW-08" "Profilo '$pid': richiede bluetooth=true ma 'hardware.bluetooth.usb_id' è vuoto nel JSON."
        return 1
    fi

    # Shut down running VMs first so VFIO GPU and USB Bluetooth are cleanly released
    assicura_vm_spente || return 1

    if [ "$need_bt" = "true" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            if find_running_vm_using_bt; then
                echo "[DRY-RUN] [E-HW-05] Bluetooth (${BT_USB_ID}) risulta allocato a VM ${BT_BUSY_VMID} (${BT_BUSY_VMNAME}): in esecuzione reale l'avvio verrebbe BLOCCATO."
            else
                echo "[DRY-RUN] Controllo guardia Bluetooth VM attive (${BT_USB_ID}): libero."
            fi
            echo "[DRY-RUN] modprobe btusb && systemctl start bluetooth.service && bluetoothctl power on"
        else
            if find_running_vm_using_bt; then
                err "E-HW-05" "Bluetooth (${BT_USB_ID}) già allocato alla VM attiva ${BT_BUSY_VMID} (${BT_BUSY_VMNAME}). Avvio di '${label}' annullato."
                return 1
            fi
            attiva_bt_host || return 1
        fi
    fi

    echo ">> Avvio della GUI Linux sull'host..."
    if ! run_cmd systemctl start lightdm; then
        err "E-PVE-06" "Avvio di lightdm.service fallito."
        return 1
    fi
    return 0
}

avvia_singola_vm() {
    local target_vmid="$1"
    require_proxmox_runtime || return 1

    local st_out cur_st
    if ! st_out="$(qm status "$target_vmid" 2>/dev/null)"; then
        err "E-PVE-01" "La VM $target_vmid non esiste su questo nodo."
        return 1
    fi
    cur_st="$(awk '{print $2}' <<< "$st_out")"
    if [ "$cur_st" = "running" ]; then
        echo ">> VM $target_vmid è già in esecuzione."
        return 0
    fi

    local cfg
    cfg="$(qm config "$target_vmid" 2>/dev/null || true)"

    local running_vms other_vmid other_cfg
    running_vms="$(qm list 2>/dev/null | awk '$3 == "running" {print $1}')"

    # 1. Non-destructive PCIe / GPU passthrough conflict check
    if grep -qE '^hostpci[0-9]+:' <<< "$cfg"; then
        if systemctl is-active --quiet lightdm 2>/dev/null; then
            err "E-HW-09" "Conflitto GPU: la GUI desktop (lightdm) è attiva sull'host. Usa Cambio Profilo per riallocare la GPU a VM $target_vmid."
            return 1
        fi
        for other_vmid in $running_vms; do
            [ "$other_vmid" = "$target_vmid" ] && continue
            other_cfg="$(qm config "$other_vmid" 2>/dev/null || true)"
            if grep -qE '^hostpci[0-9]+:' <<< "$other_cfg"; then
                err "E-HW-09" "Conflitto PCIe/GPU: la VM attiva $other_vmid occupa già un dispositivo passthrough hostpci. Usa Cambio Profilo per riallocare l'hardware."
                return 1
            fi
        done
    fi

    # 2. Non-destructive USB Bluetooth exclusivity check
    if [ -n "$BT_USB_ID" ]; then
        local uses_bt=0
        if awk -v ucfg="$USB_BT_CONFIG" -v usbid="$BT_USB_ID" '
            BEGIN { low_id = tolower(usbid); found = 0 }
            /^usb[0-9]+:/ {
                if ((ucfg != "" && index($0, ucfg) > 0) || index(tolower($0), "host=" low_id) > 0) {
                    found = 1; exit 0
                }
            }
            END { exit (found ? 0 : 1) }
        ' <<< "$cfg"; then
            uses_bt=1
        fi
        if [ "$uses_bt" -eq 1 ]; then
            if is_bt_in_use_by_host; then
                err "E-HW-06" "Conflitto Bluetooth (${BT_USB_ID}): dispositivo attivo sull'host (${BT_HOST_REASON}). Usa Cambio Profilo per trasferirlo a VM $target_vmid."
                return 1
            fi
            if find_running_vm_using_bt; then
                err "E-HW-05" "Conflitto Bluetooth (${BT_USB_ID}): già in uso dalla VM attiva ${BT_BUSY_VMID} (${BT_BUSY_VMNAME}). Usa Cambio Profilo."
                return 1
            fi
        fi
    fi

    # 3. Non-destructive Free HugePages check
    local vm_mem_mib req_gib free_hp_gib
    vm_mem_mib="$(awk '/^memory:[[:space:]]*[0-9]+/ {print $2; exit}' <<< "$cfg")"
    if [ "$DRY_RUN" -eq 0 ] && [[ "$RAM_POOL_SOURCE" == HugePages* ]] && is_pos_int "${vm_mem_mib:-0}"; then
        req_gib=$(( (vm_mem_mib + 1023) / 1024 ))
        free_hp_gib="$(get_free_hugepages_gib)"
        if [ "$free_hp_gib" -ge 0 ] && [ "$free_hp_gib" -lt "$req_gib" ]; then
            err "E-RAM-05" "HugePages libere insufficienti per VM $target_vmid: disponibili ${free_hp_gib}GiB, richieste ${req_gib}GiB. Ferma altre VM o usa Cambio Profilo."
            return 1
        fi
    fi

    # 4. Non-destructive CPU affinity overlap check against running VMs
    local target_aff other_aff c
    local -a target_cpus=() other_cpus=()
    local -A target_cpu_map=()
    target_aff="$(awk '/^affinity:[[:space:]]*/ {print $2; exit}' <<< "$cfg")"
    if [ -n "$target_aff" ] && expand_cpu_list_into "$target_aff" target_cpus; then
        for c in "${target_cpus[@]}"; do
            target_cpu_map[$c]=1
        done
        for other_vmid in $running_vms; do
            [ "$other_vmid" = "$target_vmid" ] && continue
            other_cfg="$(qm config "$other_vmid" 2>/dev/null || true)"
            other_aff="$(awk '/^affinity:[[:space:]]*/ {print $2; exit}' <<< "$other_cfg")"
            if [ -n "$other_aff" ] && expand_cpu_list_into "$other_aff" other_cpus; then
                for c in "${other_cpus[@]}"; do
                    if [ -n "${target_cpu_map[$c]:-}" ]; then
                        err "E-CPU-06" "Conflitto CPU affinity: VM $target_vmid (${target_aff}) condivide il thread CPU $c con la VM attiva $other_vmid (${other_aff}). Usa Cambio Profilo."
                        return 1
                    fi
                done
            fi
        done
    fi

    echo ">> Avvio singola VM $target_vmid (pre-check hardware superato)..."
    if ! run_cmd qm start "$target_vmid"; then
        err "E-PVE-05" "Avvio 'qm start $target_vmid' fallito."
        return 1
    fi
    return 0
}

execute_profile() {
    local pid="$1"
    if [ -z "${PROFILE_EXISTS[$pid]:-}" ]; then
        err "E-CFG-09" "Profilo '$pid' non presente in $CONFIG_FILE."
        return 1
    fi

    case "${PROFILE_TYPE[$pid]}" in
        vm_profile)   avvia_profilo_vm "$pid"; return $? ;;
        host_gui)     avvia_gui_host "$pid"; return $? ;;
        host_shell)
            assicura_vm_spente || return 1
            ferma_gui_host || return 1
            if [ -n "$BT_USB_ID" ] && is_bt_in_use_by_host; then
                disattiva_bt_host || return 1
            fi
            echo ">> Accesso alla shell Proxmox CLI concesso."
            return 0
            ;;
        shutdown_all) spegni_tutte_le_vm; return $? ;;
        *)
            err "E-CFG-08" "Tipo profilo non supportato: '${PROFILE_TYPE[$pid]}' (ID $pid)."
            return 1
            ;;
    esac
}

# =========================================================
# 8. Diagnostic Modes (--test / --validate / --list-json)
# =========================================================

format_resolved_vm_summary() {
    local pid="$1"
    local label="${PROFILE_LABEL[$pid]}"
    local def_tag=""
    [ "$pid" = "$DEFAULT_PROFILE" ] && def_tag=" [DEFAULT]"

    local details="" i tags
    for (( i=0; i<${#P_VMIDS[@]}; i++ )); do
        tags=""
        [ "${P_GPUS[i]}" = "true" ] && tags+="GPU"
        if [ "${P_BTS[i]}" = "true" ]; then
            tags+="${tags:++}BT"
        fi
        [ -z "$tags" ] && tags="${P_VGAS[i]}"
        local chunk="VM ${P_VMIDS[i]}: ${tags}, ${P_CORES[i]}c [${P_AFFINITIES[i]}], ${P_RAM_GIBS[i]}GB"
        details+="${details:+ + }${chunk}"
    done
    printf '%s (%s)%s\n' "$label" "$details" "$def_tag"
}

format_profile_summary() {
    local pid="$1"
    local label="${PROFILE_LABEL[$pid]}"
    local ptype="${PROFILE_TYPE[$pid]}"
    local def_tag=""
    [ "$pid" = "$DEFAULT_PROFILE" ] && def_tag=" [DEFAULT]"

    if [ "$ptype" = "host_gui" ]; then
        if [ "${PROFILE_HOST_BT[$pid]:-false}" = "true" ]; then
            printf '%s (BT)%s\n' "$label" "$def_tag"
        else
            printf '%s%s\n' "$label" "$def_tag"
        fi
        return 0
    fi

    if [ "$ptype" != "vm_profile" ]; then
        printf '%s%s\n' "$label" "$def_tag"
        return 0
    fi

    if ! resolve_vm_profile "$pid"; then
        printf '%s [%s: %s]%s\n' "$label" "$RESOLVE_ERR_CODE" "$RESOLVE_ERR_MSG" "$def_tag"
        return 0
    fi

    format_resolved_vm_summary "$pid"
}

run_validation() {
    local errors="$CONFIG_LOAD_ERRORS"
    local warnings="$CONFIG_LOAD_WARNINGS"
    local has_qm=0
    command -v qm >/dev/null 2>&1 && has_qm=1

    echo "=== TEST CONFIGURAZIONE PROXMOX BOOT MENU ==="
    echo "File config : $CONFIG_FILE"
    echo "Pool RAM    : ${RAM_POOL_GIB} GiB (${RAM_POOL_MIB} MiB) [fonte: ${RAM_POOL_SOURCE}]"
    echo "CPU online  : ${HOST_ONLINE_SPEC:-non rilevato}"
    echo "Pool SMT    : ${SMT_PAIRS[*]:-(vuoto)}"
    echo "Bluetooth   : ${BT_USB_ID:-(non configurato)} (slot default: ${DEFAULT_BT_SLOT})"
    if [ -n "$WEBAPP_HOST" ]; then
        echo "Web App API : http://${WEBAPP_HOST}:${WEBAPP_PORT}${WEBAPP_ENDPOINT}"
        echo "Sync API    : http://${WEBAPP_HOST}:${WEBAPP_PORT}${WEBAPP_SYNC_ENDPOINT}"
    else
        echo "Web App API : (disabilitato - webapp_host vuoto)"
    fi
    if [ -n "$WEBAPP_SYNC_TOKEN" ]; then
        echo "Sync Token  : configurato"
    else
        echo "Sync Token  : non configurato"
    fi
    echo "Hookscript  : ${HOOKSCRIPT:-(nessuno)}"
    echo "Default ID  : ${DEFAULT_PROFILE} (timeout ${TIMEOUT}s)"
    echo ""

    if [ "$has_qm" -eq 0 ]; then
        warn "W-ENV-01" "Comando 'qm' non disponibile: controllo esistenza VM su nodo saltato."
        warnings=$((warnings + 1))
    fi

    local pid ptype i vmid w_entry w_code w_msg
    for pid in "${PROFILE_IDS[@]}"; do
        ptype="${PROFILE_TYPE[$pid]}"
        case "$ptype" in
            vm_profile)
                if resolve_vm_profile "$pid"; then
                    echo "[OK]  Profilo $pid -> $(format_resolved_vm_summary "$pid")"
                    for w_entry in "${RESOLVE_WARNINGS[@]}"; do
                        IFS='|' read -r w_code w_msg <<< "$w_entry"
                        echo "      [$w_code] $w_msg"
                        warnings=$((warnings + 1))
                    done
                    if [ "$has_qm" -eq 1 ]; then
                        for (( i=0; i<${#P_VMIDS[@]}; i++ )); do
                            vmid="${P_VMIDS[i]}"
                            if ! qm status "$vmid" >/dev/null 2>&1; then
                                echo "      [W-PVE-01] VM $vmid non risulta presente su questo nodo Proxmox."
                                warnings=$((warnings + 1))
                            fi
                        done
                    fi
                else
                    echo "[ERR] Profilo $pid -> [$RESOLVE_ERR_CODE] $RESOLVE_ERR_MSG"
                    errors=$((errors + 1))
                fi
                ;;
            host_gui)
                echo "[OK]  Profilo $pid -> $(format_profile_summary "$pid") [type=$ptype, bluetooth=${PROFILE_HOST_BT[$pid]:-false}]"
                if [ "${PROFILE_HOST_BT[$pid]:-false}" = "true" ]; then
                    if ! systemctl cat bluetooth.service >/dev/null 2>&1; then
                        echo "      [W-ENV-02] bluetooth.service non trovato: installa 'bluez' (disabilitato al boot) per usare host_gui con bluetooth=true."
                        warnings=$((warnings + 1))
                    fi
                fi
                ;;
            host_shell|shutdown_all)
                echo "[OK]  Profilo $pid -> $(format_profile_summary "$pid") [type=$ptype]"
                ;;
            *)
                echo "[ERR] Profilo $pid -> [E-CFG-08] Tipo profilo non valido: '$ptype'"
                errors=$((errors + 1))
                ;;
        esac
    done

    echo ""
    if [ "$errors" -gt 0 ]; then
        echo "=== TEST FALLITO ($errors errori, $warnings avvisi) ==="
        return 1
    fi
    echo "=== TEST SUPERATO (0 errori, $warnings avvisi) ==="
    return 0
}

export_list_json() {
    local -a items=()
    local pid ptype label i
    for pid in "${PROFILE_IDS[@]}"; do
        ptype="${PROFILE_TYPE[$pid]}"
        label="${PROFILE_LABEL[$pid]}"
        if [ "$ptype" = "vm_profile" ]; then
            if ! resolve_vm_profile "$pid"; then
                err "$RESOLVE_ERR_CODE" "Impossibile esportare JSON: $RESOLVE_ERR_MSG"
                return 1
            fi
            local -a vm_objs=()
            for (( i=0; i<${#P_VMIDS[@]}; i++ )); do
                local vmid_i="${P_VMIDS[i]}"
                local vm_name="${VM_NAME[$vmid_i]:-}"
                [ -z "$vm_name" ] && vm_name="VM $vmid_i"
                vm_objs+=("$(jq -n \
                    --argjson vmid "${P_VMIDS[i]}" \
                    --arg name "$vm_name" \
                    --argjson cores "${P_CORES[i]}" \
                    --arg affinity "${P_AFFINITIES[i]}" \
                    --argjson ram_pct "${P_RAM_PCTS[i]}" \
                    --argjson ram_gib "${P_RAM_GIBS[i]}" \
                    --argjson ram_mib "${P_RAM_MIBS[i]}" \
                    --argjson gpu "${P_GPUS[i]}" \
                    --argjson bluetooth "${P_BTS[i]}" \
                    --arg vga "${P_VGAS[i]}" \
                    '{vmid:$vmid, name:$name, cores:$cores, affinity:$affinity, ram_pct:$ram_pct, ram_gib:$ram_gib, ram_mib:$ram_mib, gpu:$gpu, bluetooth:$bluetooth, vga:$vga}')")
            done
            local vms_json
            vms_json=$(printf '%s\n' "${vm_objs[@]}" | jq -s '.')
            items+=("$(jq -n --arg id "$pid" --arg label "$label" --arg type "$ptype" --argjson vms "$vms_json" '{id:$id, label:$label, type:$type, vms:$vms}')")
        elif [ "$ptype" = "host_gui" ]; then
            items+=("$(jq -n --arg id "$pid" --arg label "$label" --arg type "$ptype" --argjson bluetooth "${PROFILE_HOST_BT[$pid]:-false}" '{id:$id, label:$label, type:$type, bluetooth:$bluetooth}')")
        else
            items+=("$(jq -n --arg id "$pid" --arg label "$label" --arg type "$ptype" '{id:$id, label:$label, type:$type}')")
        fi
    done

    printf '%s\n' "${items[@]}" | jq -s \
        --arg schema_version "2.1" \
        --argjson ram_pool_gib "$RAM_POOL_GIB" \
        --argjson ram_pool_mib "$RAM_POOL_MIB" \
        --arg ram_pool_source "$RAM_POOL_SOURCE" \
        --arg default_profile "$DEFAULT_PROFILE" \
        '{schema_version:$schema_version, ram_pool_gib:$ram_pool_gib, ram_pool_mib:$ram_pool_mib, ram_pool_source:$ram_pool_source, default_profile:$default_profile, profiles:.}'
}

# =========================================================
# 9. Configuration Bootstrap & CLI Mode Dispatch
# =========================================================

load_configuration
CFG_OK=$?
detect_ram_pool

if [ "$VALIDATE_ONLY" -eq 1 ]; then
    run_validation
    exit $?
fi

if [ "$DAEMON_MODE" -eq 0 ] && [ "$CFG_OK" -ne 0 ]; then
    err "E-CFG-02" "Configurazione non valida. Esegui '$(basename "$0") --test' per il dettaglio completo."
    exit 1
fi

if [ "$LIST_JSON" -eq 1 ]; then
    export_list_json
    exit $?
fi

if [ -n "$CLI_PROFILE" ]; then
    execute_profile_locked "$CLI_PROFILE"
    exit $?
fi

if [ -n "$START_SINGLE_VM" ]; then
    avvia_singola_vm_locked "$START_SINGLE_VM"
    exit $?
fi

# =========================================================
# 10. Web App Push-Sync & Remote Profile Check (State-Pull)
# =========================================================

# Publishes the resolved v2.1 catalog snapshot to the Web App control plane.
# mode=strict      -> synchronous, verbose, real exit codes (0 on HTTP 2xx, 1 on error)
# mode=best_effort -> silent, never blocks or fails the boot (always returns 0)
sync_profiles_to_webapp() {
    local mode="${1:-best_effort}"
    local strict=0
    [ "$mode" = "strict" ] && strict=1

    if [ -z "$WEBAPP_HOST" ]; then
        if [ "$strict" -eq 1 ]; then
            err "E-NET-01" "'settings.webapp_host' non configurato: Push-Sync verso la Web App impossibile."
            return 1
        fi
        return 0
    fi

    if ! command -v curl >/dev/null 2>&1; then
        warn "W-ENV-01" "'curl' non installato: Push-Sync verso la Web App saltato."
        [ "$strict" -eq 1 ] && return 1
        return 0
    fi

    local payload
    if ! payload=$(export_list_json); then
        err "E-CFG-02" "Impossibile generare il payload JSON dei profili per il Push-Sync."
        return 1
    fi

    local endpoint="http://${WEBAPP_HOST}:${WEBAPP_PORT}${WEBAPP_SYNC_ENDPOINT}"
    local -a curl_args=(-sS -m 5 --connect-timeout 2 -X POST -H "Content-Type: application/json")
    if [ -n "$WEBAPP_SYNC_TOKEN" ]; then
        curl_args+=(-H "Authorization: Bearer ${WEBAPP_SYNC_TOKEN}")
    fi

    [ "$strict" -eq 1 ] && echo ">> Push-Sync profili verso ${endpoint}..."

    local resp_with_code curl_rc http_code body
    resp_with_code=$(curl "${curl_args[@]}" --data-binary @- -w $'\n%{http_code}' "$endpoint" <<< "$payload" 2>/dev/null)
    curl_rc=$?

    if [ "$curl_rc" -ne 0 ]; then
        if [ "$strict" -eq 1 ]; then
            err "E-NET-01" "Web App non raggiungibile (curl exit=$curl_rc)."
            return 1
        fi
        return 0
    fi

    http_code="${resp_with_code##*$'\n'}"
    body="${resp_with_code%$'\n'*}"

    if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
        if [ "$strict" -eq 1 ]; then
            echo "[OK] Push-Sync completato (HTTP ${http_code})."
            [ -n "$body" ] && echo "     Risposta: ${body}"
        fi
        return 0
    fi

    if [ "$strict" -eq 1 ]; then
        err "E-NET-01" "Web App ha risposto HTTP ${http_code}: ${body}"
        return 1
    fi
    return 0
}

if [ "$SYNC_ONLY" -eq 1 ]; then
    sync_profiles_to_webapp "strict"
    exit $?
fi

# =========================================================
# Boot execution report (best-effort, fire-and-forget)
# =========================================================
# Sends the outcome of a profile execution to the Web App
# (POST /api/proxmox/boot-report) reusing the same sync token as Push-Sync.
# Never blocks or fails the boot flow: short timeouts, silent skip when the
# Web App or the token is not configured, and profile ids are sanitized to a
# safe character set before being embedded in the JSON payload.
invia_boot_report() {
    local profile_id="$1" outcome="$2" source="$3" detail="${4:-}"

    if [ -z "$WEBAPP_HOST" ] || [ -z "$WEBAPP_SYNC_TOKEN" ]; then
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        return 0
    fi

    # Defensive sanitization: keep only [A-Za-z0-9._-] so the JSON payload can
    # never be broken by unexpected characters coming from the config file.
    local safe_id="${profile_id//[^a-zA-Z0-9._-]/}"
    if [ -z "$safe_id" ]; then
        return 0
    fi

    local payload
    payload=$(printf '{"profileId":"%s","outcome":"%s","source":"%s","detail":"%s","reportedAt":"%s"}' \
        "$safe_id" "$outcome" "$source" "$detail" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")

    curl -s -m 5 --connect-timeout 2 -X POST \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${WEBAPP_SYNC_TOKEN}" \
        --data-binary "$payload" \
        "http://${WEBAPP_HOST}:${WEBAPP_PORT}/api/proxmox/boot-report" >/dev/null 2>&1 || \
        warn "W-NET-01" "Boot report non consegnato (best-effort, profilo '$safe_id')."

    return 0
}

# =========================================================
# Live Orchestration Agent (--daemon Outbound Long-Polling)
# =========================================================
invia_live_command_report() {
    local command_id="$1" outcome="$2" detail="${3:-}"

    if [ -z "$WEBAPP_HOST" ] || [ -z "$WEBAPP_SYNC_TOKEN" ]; then
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        return 0
    fi

    local safe_id="${command_id//[^a-zA-Z0-9._-]/}"
    if [ -z "$safe_id" ]; then
        return 0
    fi

    local payload
    payload=$(jq -cn \
        --arg commandId "$safe_id" \
        --arg outcome "$outcome" \
        --arg detail "${detail:0:500}" \
        '{commandId:$commandId, outcome:$outcome, detail:$detail}')

    curl -s -m 8 --connect-timeout 3 -X POST \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer ${WEBAPP_SYNC_TOKEN}" \
        --data-binary "$payload" \
        "http://${WEBAPP_HOST}:${WEBAPP_PORT}/api/proxmox/live-command" >/dev/null 2>&1 || \
        warn "W-NET-02" "Report comando live '$safe_id' non consegnato."

    return 0
}

run_live_subcommand() {
    "$SELF_SCRIPT" --config "$CONFIG_FILE" "$@"
}

processa_live_command_once() {
    local wait_sec="${1:-25}"

    if [ -z "$WEBAPP_HOST" ] || [ -z "$WEBAPP_SYNC_TOKEN" ]; then
        return 2
    fi
    if ! command -v curl >/dev/null 2>&1; then
        return 2
    fi

    local endpoint="http://${WEBAPP_HOST}:${WEBAPP_PORT}/api/proxmox/live-command?consume=true&wait=${wait_sec}"
    local max_time=$((wait_sec + 10))
    local resp_with_code curl_rc http_code body
    resp_with_code=$(curl -sS -m "$max_time" --connect-timeout 3 \
        -H "Authorization: Bearer ${WEBAPP_SYNC_TOKEN}" \
        -w $'\n%{http_code}' "$endpoint" 2>/dev/null)
    curl_rc=$?

    if [ "$curl_rc" -ne 0 ]; then
        return 2
    fi

    http_code="${resp_with_code##*$'\n'}"
    body="${resp_with_code%$'\n'*}"

    if [[ ! "$http_code" =~ ^2[0-9][0-9]$ ]]; then
        return 2
    fi
    if [ -z "$body" ] || ! jq -e . <<< "$body" >/dev/null 2>&1; then
        return 0
    fi

    local active cmd_id cmd_kind cmd_prof cmd_vmid
    active=$(jq -r 'if .active == true then "true" else "false" end' <<< "$body" 2>/dev/null)
    if [ "$active" != "true" ]; then
        return 0
    fi

    cmd_id=$(jq -r '.command.id // ""' <<< "$body" 2>/dev/null)
    cmd_kind=$(jq -r '.command.kind // ""' <<< "$body" 2>/dev/null)
    cmd_prof=$(jq -r 'if .command.profileId == null then "" else (.command.profileId | tostring) end' <<< "$body" 2>/dev/null)
    cmd_vmid=$(jq -r 'if .command.vmid == null then "" else (.command.vmid | tostring) end' <<< "$body" 2>/dev/null)

    if [ -z "$cmd_id" ]; then
        return 0
    fi

    local exec_out exec_rc last_err
    case "$cmd_kind" in
        apply_profile)
            if [ -z "$cmd_prof" ]; then
                invia_live_command_report "$cmd_id" "failed" "ID profilo mancante nel comando apply_profile."
                return 0
            fi
            echo "[live-agent] Esecuzione profilo a caldo '$cmd_prof' (cmd=$cmd_id)..."
            exec_out="$(run_live_subcommand --profile "$cmd_prof" 2>&1)"
            exec_rc=$?
            printf '%s\n' "$exec_out"
            if [ "$exec_rc" -eq 0 ]; then
                invia_live_command_report "$cmd_id" "succeeded" "Profilo '$cmd_prof' applicato a caldo con successo."
                invia_boot_report "$cmd_prof" "executed" "live" "live agent hot-switch"
            else
                last_err="$(grep -E 'ERRORE:|fallit' <<< "$exec_out" | tail -n 1)"
                [ -z "$last_err" ] && last_err="$(tail -n 1 <<< "$exec_out")"
                invia_live_command_report "$cmd_id" "failed" "${last_err:-Applicazione profilo '$cmd_prof' fallita (rc=$exec_rc).}"
                invia_boot_report "$cmd_prof" "failed" "live" "${last_err:-live agent hot-switch failed}"
            fi
            ;;
        start_vm)
            if [[ ! "$cmd_vmid" =~ ^[1-9][0-9]*$ ]]; then
                invia_live_command_report "$cmd_id" "failed" "VMID non valido nel comando start_vm."
                return 0
            fi
            echo "[live-agent] Avvio singola VM $cmd_vmid con pre-check hardware (cmd=$cmd_id)..."
            exec_out="$(run_live_subcommand --start-vm "$cmd_vmid" 2>&1)"
            exec_rc=$?
            printf '%s\n' "$exec_out"
            if [ "$exec_rc" -eq 0 ]; then
                invia_live_command_report "$cmd_id" "succeeded" "VM $cmd_vmid avviata correttamente."
            else
                last_err="$(grep -E 'ERRORE:|Conflitto|insufficienti' <<< "$exec_out" | tail -n 1)"
                [ -z "$last_err" ] && last_err="$(tail -n 1 <<< "$exec_out")"
                invia_live_command_report "$cmd_id" "failed" "${last_err:-Avvio VM $cmd_vmid bloccato o fallito (rc=$exec_rc).}"
            fi
            ;;
        *)
            invia_live_command_report "$cmd_id" "failed" "Tipo comando live non supportato: '$cmd_kind'."
            ;;
    esac

    return 0
}

refresh_daemon_webapp_settings() {
    [ -r "$CONFIG_FILE" ] || return 1
    local raw
    if ! raw=$(jq -r '[
        (.settings.webapp_host // ""),
        ((.settings.webapp_port // 3000) | tostring),
        (.settings.webapp_sync_token // "")
    ] | join("\u001f")' "$CONFIG_FILE" 2>/dev/null); then
        return 1
    fi
    local h p t
    IFS="$US" read -r h p t <<< "$raw"
    WEBAPP_HOST="$h"
    is_pos_int "$p" && WEBAPP_PORT="$p"
    WEBAPP_SYNC_TOKEN="$t"
    return 0
}

run_daemon_loop() {
    echo "[live-agent] Avvio demone in ascolto comandi live (config: $CONFIG_FILE)..."
    local rc
    while true; do
        refresh_daemon_webapp_settings || true
        if [ -z "$WEBAPP_HOST" ] || [ -z "$WEBAPP_SYNC_TOKEN" ] || [ "$WEBAPP_SYNC_TOKEN" = "replace-with-a-long-random-secret" ]; then
            sleep 5
            continue
        fi
        processa_live_command_once 25
        rc=$?
        if [ "$rc" -eq 2 ]; then
            sleep 5
        else
            sleep 0.2
        fi
    done
}

if [ "$DAEMON_MODE" -eq 1 ]; then
    run_daemon_loop
    exit $?
fi

controlla_profilo_remoto() {
    if [ -z "$WEBAPP_HOST" ]; then
        echo ">> Web App non configurata (webapp_host vuoto). Proseguo con menu locale."
        echo ""
        return 0
    fi

    if ! command -v curl >/dev/null 2>&1; then
        warn "W-ENV-01" "'curl' non installato: impossibile interrogare la Web App. Proseguo con menu locale."
        return 0
    fi

    local endpoint="http://${WEBAPP_HOST}:${WEBAPP_PORT}${WEBAPP_ENDPOINT}"
    echo ">> Interrogazione Web App (${endpoint}) per profili prenotati..."

    local -a curl_args=(-sS -m 3 --connect-timeout 2 -w $'\n%{http_code}')
    if [ -n "$WEBAPP_SYNC_TOKEN" ]; then
        curl_args+=(-H "Authorization: Bearer ${WEBAPP_SYNC_TOKEN}")
    fi

    # Retry budget: try up to STATE_PULL_MAX_ATTEMPTS times with a 2s base delay
    # that doubles each round (2s, 4s, 8s) capped at STATE_PULL_MAX_BACKOFF_S, so
    # the whole State-Pull window stays under ~30s before we fall back to the menu.
    local STATE_PULL_MAX_ATTEMPTS=4
    local STATE_PULL_BASE_BACKOFF_S=2
    local STATE_PULL_MAX_BACKOFF_S=8
    local attempt=1 backoff

    while [ "$attempt" -le "$STATE_PULL_MAX_ATTEMPTS" ]; do
        local resp_with_code curl_rc http_code body prof
        resp_with_code=$(curl "${curl_args[@]}" "$endpoint" 2>/dev/null)
        curl_rc=$?

        if [ "$curl_rc" -eq 0 ]; then
            http_code="${resp_with_code##*$'\n'}"
            body="${resp_with_code%$'\n'*}"

            if [[ "$http_code" =~ ^2[0-9][0-9]$ ]]; then
                if [ -z "$body" ]; then
                    echo ">> Nessun profilo remoto prenotato. Proseguo con menu locale."
                    echo ""
                    return 0
                fi

                if ! jq -e . <<< "$body" >/dev/null 2>&1; then
                    warn "E-NET-02" "Risposta Web App non è JSON valido. Proseguo con menu locale."
                    echo ""
                    return 0
                fi

                prof=$(jq -r 'if .profile == null then "" else (.profile | tostring) end' <<< "$body" 2>/dev/null)
                if [ -z "$prof" ]; then
                    echo ">> Nessun profilo remoto prenotato. Proseguo con menu locale."
                    echo ""
                    return 0
                fi

                if [ -z "${PROFILE_EXISTS[$prof]:-}" ]; then
                    warn "E-NET-03" "La Web App ha richiesto il profilo '$prof', ma non esiste in $CONFIG_FILE. Proseguo con menu locale."
                    echo ""
                    return 0
                fi

                echo "=========================================================="
                echo ">> TROVATO PROFILO PRENOTATO DA REMOTO: OPZIONE $prof"
                echo "=========================================================="
                sleep 1
                if execute_profile_locked "$prof"; then
                    invia_boot_report "$prof" executed remote "remote state-pull profile"
                    if [ "${PROFILE_TYPE[$prof]:-}" = "host_shell" ]; then
                        exit 0
                    fi
                else
                    invia_boot_report "$prof" failed remote "remote state-pull profile"
                    warn "E-EXEC-01" "Esecuzione del profilo remoto '$prof' fallita. Proseguo con il menu locale."
                fi
                FIRST_RUN=0
                echo ""
                read -rp "Premi INVIO per tornare al menu..." || true
                return 0
            fi

            warn "E-NET-01" "Web App ha risposto HTTP ${http_code} (tentativo ${attempt}/${STATE_PULL_MAX_ATTEMPTS})."
        else
            warn "E-NET-01" "Web App non raggiungibile (curl exit=$curl_rc, tentativo ${attempt}/${STATE_PULL_MAX_ATTEMPTS})."
        fi

        if [ "$attempt" -lt "$STATE_PULL_MAX_ATTEMPTS" ]; then
            backoff=$((STATE_PULL_BASE_BACKOFF_S * (2 ** (attempt - 1))))
            if [ "$backoff" -gt "$STATE_PULL_MAX_BACKOFF_S" ]; then
                backoff="$STATE_PULL_MAX_BACKOFF_S"
            fi
            echo ">> Nuovo tentativo tra ${backoff}s..."
            sleep "$backoff"
        fi
        attempt=$((attempt + 1))
    done

    warn "E-NET-01" "Web App non raggiungibile dopo ${STATE_PULL_MAX_ATTEMPTS} tentativi. Proseguo con menu locale."
    echo ""
}

if [ "$BOOT_MODE" -eq 1 ]; then
    # Best-effort Push-Sync in a silent non-blocking background subshell:
    # adds zero latency to the boot even when the Web App is unreachable.
    if [ -n "$WEBAPP_HOST" ]; then
        ( sync_profiles_to_webapp "best_effort" >/dev/null 2>&1 ) &
    fi
    controlla_profilo_remoto
fi

# =========================================================
# 11. Interactive Menu Main Loop
# =========================================================

MANUAL_EXIT_ENABLED=0
if [ "$BOOT_MODE" -eq 0 ] && [ -z "${PROFILE_EXISTS[q]:-}" ] && [ -z "${PROFILE_EXISTS[Q]:-}" ]; then
    MANUAL_EXIT_ENABLED=1
fi

SINGLE_KEY_MODE=1
for _pid in "${PROFILE_IDS[@]}"; do
    if [ "${#_pid}" -gt 1 ]; then
        SINGLE_KEY_MODE=0
        break
    fi
done

while true; do
    clear
    echo "=========================================================================="
    echo "  PROXMOX SYSTEM BOOT MENU  [Pool HugePages: ${RAM_POOL_GIB} GiB / ${RAM_POOL_MIB} MiB]"
    echo "=========================================================================="
    for _pid in "${PROFILE_IDS[@]}"; do
        printf " %2s) %s\n" "$_pid" "$(format_profile_summary "$_pid")"
    done
    if [ "$MANUAL_EXIT_ENABLED" -eq 1 ]; then
        printf "  q) Esci dal menu (torna alla shell senza toccare le VM)\n"
    fi
    echo "=========================================================================="
    echo ""

    # Flush residual input buffer
    while read -r -t 0.1 -n 1 _discard; do : ; done

    choice=""

    if [ "$FIRST_RUN" -eq 1 ]; then
        if [ "$SINGLE_KEY_MODE" -eq 1 ] && [ "$TIMEOUT" -gt 0 ]; then
            tput civis 2>/dev/null || true
            end_time=$((SECONDS + TIMEOUT))
            while [ "$SECONDS" -lt "$end_time" ]; do
                rem=$((end_time - SECONDS))
                printf "\rSeleziona opzione [Avvio default '%s' tra %2d s]: " "$DEFAULT_PROFILE" "$rem"
                if read -s -t 1 -n 1 key; then
                    if [ -n "$key" ] && [ -n "${PROFILE_EXISTS[$key]:-}" ]; then
                        choice="$key"
                        break
                    fi
                fi
            done
            tput cnorm 2>/dev/null || true
        elif [ "$TIMEOUT" -gt 0 ]; then
            read -rp "Seleziona ID profilo + INVIO [Default '${DEFAULT_PROFILE}' tra ${TIMEOUT}s]: " -t "$TIMEOUT" choice || true
        else
            choice="$DEFAULT_PROFILE"
        fi

        if [ -z "$choice" ]; then
            choice="$DEFAULT_PROFILE"
            FIRST_RUN=0
            echo -e "\n\nTempo scaduto! Avvio opzione predefinita ($DEFAULT_PROFILE)..."
            if execute_profile_locked "$DEFAULT_PROFILE"; then
                invia_boot_report "$DEFAULT_PROFILE" executed default "default countdown fallback"
                if [ "${PROFILE_TYPE[$DEFAULT_PROFILE]:-}" = "host_shell" ]; then
                    exit 0
                fi
            else
                invia_boot_report "$DEFAULT_PROFILE" failed default "default countdown fallback"
                warn "E-EXEC-01" "Avvio del profilo predefinito '$DEFAULT_PROFILE' fallito. Selezione manuale richiesta."
            fi
            echo ""
            read -rp "Premi INVIO per tornare al menu..." || true
            continue
        else
            echo -e "\n\nOpzione selezionata: $choice"
        fi
        FIRST_RUN=0
    else
        if ! read -rp "Seleziona un'opzione: " choice; then
            echo ""
            exit 0
        fi
    fi

    echo ""

    if [ "$MANUAL_EXIT_ENABLED" -eq 1 ] && { [ "$choice" = "q" ] || [ "$choice" = "Q" ]; }; then
        echo ">> Uscita dal menu."
        exit 0
    fi

    if [ -z "${PROFILE_EXISTS[$choice]:-}" ]; then
        echo "Opzione '$choice' non valida."
        sleep 1
        continue
    fi

    selected_type="${PROFILE_TYPE[$choice]}"
    if execute_profile_locked "$choice"; then
        if [ "$selected_type" = "host_shell" ]; then
            exit 0
        fi
    fi

    read -rp "Premi INVIO per tornare al menu..." || true
done
