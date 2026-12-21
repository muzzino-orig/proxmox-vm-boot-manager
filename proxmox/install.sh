#!/usr/bin/env bash
set -euo pipefail

# =========================================================
# Proxmox Host Plane Installer (C1 - Final Audited)
#
# Idempotent installer for the dual-plane boot orchestrator on
# Proxmox VE (7.x / 8.x / 9.x, standalone or cluster, with or
# without getty@tty1 enabled at boot). Deploys:
#   - vm-boot-menu.sh             -> /usr/local/bin/vm-boot-menu.sh
#   - vm-boot-menu.json           -> /usr/local/bin/vm-boot-menu.json (only if absent)
#   - vm-boot-menu.service        -> /etc/systemd/system/  (boot menu trigger, C2)
#   - vm-boot-agent.service       -> /etc/systemd/system/  (live long-poll daemon)
#   - vm-boot-sync.service/.timer -> /etc/systemd/system/  (catalog Push-Sync, A4)
#   - pin-smt-1to1.sh             -> snippet storage       (SMT QEMU hookscript)
#
# Safe to re-run. `--uninstall` reverses it, restores the original
# getty@tty1 state, and preserves the JSON config unless `--purge-config`
# is given. No secrets are read or written here.
# =========================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --- Source assets (repo reference layout) -----------------
BOOT_SCRIPT_SRC="${SCRIPT_DIR}/vm-boot-menu.sh"
BOOT_CONFIG_SRC="${SCRIPT_DIR}/vm-boot-menu.json.example"
HOOKSCRIPT_SRC="${SCRIPT_DIR}/pin-smt-1to1.sh"
MENU_SERVICE_SRC="${SCRIPT_DIR}/vm-boot-menu.service"
AGENT_SERVICE_SRC="${SCRIPT_DIR}/vm-boot-agent.service"
SYNC_SERVICE_SRC="${SCRIPT_DIR}/vm-boot-sync.service"
SYNC_TIMER_SRC="${SCRIPT_DIR}/vm-boot-sync.timer"

# --- Target paths (single source of truth) -----------------
BIN_DIR="/usr/local/bin"
SYSTEMD_DIR="/etc/systemd/system"
BOOT_SCRIPT="${BIN_DIR}/vm-boot-menu.sh"
BOOT_CONFIG="${BIN_DIR}/vm-boot-menu.json"
MENU_SERVICE="${SYSTEMD_DIR}/vm-boot-menu.service"
AGENT_SERVICE="${SYSTEMD_DIR}/vm-boot-agent.service"
SYNC_SERVICE="${SYSTEMD_DIR}/vm-boot-sync.service"
SYNC_TIMER="${SYSTEMD_DIR}/vm-boot-sync.timer"
STORAGE_CFG="/etc/pve/storage.cfg"
STATE_DIR="/var/lib/vm-boot-menu"
GETTY_STATE_FILE="${STATE_DIR}/getty-tty1.state"

# --- Legacy tty1 cleanup paths (overridable for testing; defaults unchanged) ---
LEGACY_DROPIN_DIR="/etc/systemd/system/getty@tty1.service.d"
LEGACY_PROFILE_FILES=("/root/.bash_profile" "/root/.profile" "/root/.bashrc")
LEGACY_BACKUP_ROOT="/root"

# --- Runtime resolved state (avoid subshell loss) ----------
RESOLVED_SNIPPETS_DIR=""
RESOLVED_STORAGE=""
GETTY_ORIG_STATE=""
CONFIG_CREATED_FROM_TEMPLATE=0

# --- Flags -------------------------------------------------
DRY_RUN=0
NO_SYNC=0
NO_SMT=0
UNINSTALL=0
PURGE_CONFIG=0
ENABLE_MENU=0
DISABLE_MENU=0
DISABLE_AGENT=0
CLEAN_LEGACY=0
CONFIG_SRC=""
SNIPPETS_DIR=""

err() { printf '[install] ERRORE: %s\n' "$1" >&2; }
warn() { printf '[install] AVVISO: %s\n' "$1"; }
info() { printf '[install] %s\n' "$1"; }

usage() {
    cat <<USAGE
Uso: $(basename "$0") [opzioni]

Installer idempotente del piano host Proxmox (boot orchestrator + unit systemd + hookscript SMT).

Opzioni:
  --dry-run          Mostra il piano senza eseguire alcuna mutazione.
  --config <file>    Sorgente JSON alternativa (default: vm-boot-menu.json.example).
  --snippets-dir <p> Directory snippet dove installare/rimuovere pin-smt-1to1.sh
                     (default: rilevata da settings.hookscript o dallo storage PVE).
  --no-smt           Non installare il hookscript QEMU pin-smt-1to1.sh.
  --no-sync          Non eseguire il Push-Sync iniziale (--sync) dopo l'installazione.
  --enable-menu      Abilita vm-boot-menu.service su tty1 al boot (preserva lo stato
                     originale di getty@tty1 e lo ripristina all'uscita se era enabled).
  --disable-menu     Disabilita vm-boot-menu.service e ripristina lo stato originale di getty@tty1.
  --disable-agent    Non abilitare/avviare vm-boot-agent.service (demone comandi live dalla Web App).
  --clean-legacy     Rimuove (con backup) vecchi autologin tty1 e hook in .bash_profile/.bashrc.
  --uninstall        Rimuove unit systemd, hookscript e script installati e ripristina getty@tty1.
  --purge-config     Con --uninstall: rimuove anche /usr/local/bin/vm-boot-menu.json.
  -h, --help         Mostra questo aiuto.
USAGE
}

# --- Argument parsing --------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)       DRY_RUN=1; shift ;;
        --no-sync)       NO_SYNC=1; shift ;;
        --no-smt)        NO_SMT=1; shift ;;
        --uninstall)     UNINSTALL=1; shift ;;
        --purge-config)  PURGE_CONFIG=1; shift ;;
        --enable-menu)   ENABLE_MENU=1; shift ;;
        --disable-menu)  DISABLE_MENU=1; shift ;;
        --disable-agent|--no-agent) DISABLE_AGENT=1; shift ;;
        --clean-legacy)  CLEAN_LEGACY=1; shift ;;
        --config)
            if [ $# -lt 2 ] || [ -z "${2:-}" ]; then err "Percorso file mancante dopo --config."; exit 1; fi
            CONFIG_SRC="$2"; shift 2 ;;
        --snippets-dir)
            if [ $# -lt 2 ] || [ -z "${2:-}" ]; then err "Percorso file mancante dopo --snippets-dir."; exit 1; fi
            SNIPPETS_DIR="$2"; shift 2 ;;
        -h|--help)       usage; exit 0 ;;
        *)               err "Opzione sconosciuta: '$1'."; usage >&2; exit 1 ;;
    esac
done

# Validate flag combinations early
if [ "$ENABLE_MENU" -eq 1 ] && [ "$DISABLE_MENU" -eq 1 ]; then
    err "Opzioni incompatibili: --enable-menu e --disable-menu."
    exit 1
fi
if [ "$PURGE_CONFIG" -eq 1 ] && [ "$UNINSTALL" -eq 0 ]; then
    err "--purge-config richiede --uninstall."
    exit 1
fi
if [ "$UNINSTALL" -eq 1 ] && { [ "$ENABLE_MENU" -eq 1 ] || [ "$DISABLE_MENU" -eq 1 ] || [ "$DISABLE_AGENT" -eq 1 ]; }; then
    err "Opzioni incompatibili: --uninstall non può essere combinato con --enable-menu/--disable-menu/--disable-agent."
    exit 1
fi

# run_cmd honours --dry-run: every mutating command flows through it.
run_cmd() {
    if [ "$DRY_RUN" -eq 1 ]; then
        info "[DRY-RUN] $*"
    else
        "$@"
    fi
}

# preflight_install — verifies all required source files and bash syntax before mutating anything.
preflight_install() {
    local missing=0
    local required=("$BOOT_SCRIPT_SRC" "$MENU_SERVICE_SRC" "$AGENT_SERVICE_SRC" "$SYNC_SERVICE_SRC" "$SYNC_TIMER_SRC")

    if [ ! -f "$BOOT_CONFIG" ]; then
        required+=("${CONFIG_SRC:-$BOOT_CONFIG_SRC}")
    fi
    if [ "$NO_SMT" -eq 0 ]; then
        required+=("$HOOKSCRIPT_SRC")
    fi

    local f
    for f in "${required[@]}"; do
        if [ ! -f "$f" ]; then
            err "Asset sorgente mancante: $f"
            missing=1
        fi
    done

    if [ "$missing" -ne 0 ]; then
        err "Pre-flight fallito: nessuna modifica applicata al sistema."
        return 1
    fi

    if ! bash -n "$BOOT_SCRIPT_SRC"; then
        err "Errore di sintassi Bash in: $BOOT_SCRIPT_SRC"
        return 1
    fi
    if [ "$NO_SMT" -eq 0 ] && ! bash -n "$HOOKSCRIPT_SRC"; then
        err "Errore di sintassi Bash in: $HOOKSCRIPT_SRC"
        return 1
    fi

    if ! command -v qm >/dev/null 2>&1 || [ ! -d /etc/pve ]; then
        warn "Ambiente Proxmox VE non rilevato (/etc/pve o 'qm' assenti). Procedo comunque."
    else
        local pve_ver
        pve_ver="$(pveversion 2>/dev/null || echo 'PVE')"
        info "Ambiente rilevato: ${pve_ver}"
    fi
}

# read_json_hookscript <file> — extracts .settings.hookscript via jq or python3.
read_json_hookscript() {
    local cfg="$1"
    [ -f "$cfg" ] || return 0

    if command -v jq >/dev/null 2>&1; then
        jq -r '.settings.hookscript // ""' "$cfg" 2>/dev/null || true
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c '
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
    print((data.get("settings") or {}).get("hookscript") or "")
except Exception:
    pass
' "$cfg" 2>/dev/null || true
    fi
}

# install_local_file <src> <dst> <mode> — idempotent copy for local root-owned paths.
install_local_file() {
    local src="$1" dst="$2" mode="$3"
    run_cmd install -o root -g root -D -m "$mode" "$src" "$dst"
    info "Installato ${dst} (${mode})"
}

# install_config — copies the JSON template only when absent; warns on weak permissions.
install_config() {
    if [ -f "$BOOT_CONFIG" ]; then
        warn "Config già presente, non sovrascritta: ${BOOT_CONFIG}"
        local perms
        perms="$(stat -c '%a' "$BOOT_CONFIG" 2>/dev/null || echo "")"
        if [ -n "$perms" ] && [ "${perms: -1}" != "0" ]; then
            warn "Permessi larghi su ${BOOT_CONFIG} (${perms}): consigliato 'chmod 0600 ${BOOT_CONFIG}' se contiene token."
        fi
        return 0
    fi
    local src="${CONFIG_SRC:-$BOOT_CONFIG_SRC}"
    run_cmd install -o root -g root -D -m 0600 "$src" "$BOOT_CONFIG"
    CONFIG_CREATED_FROM_TEMPLATE=1
    warn "Config creata da template in ${BOOT_CONFIG} (0600) — inserisci i valori reali (webapp_host, sync token, hookscript)."
}

# clean_profile_file <file> <backup_dir> — safely removes legacy tty1/vm-boot-menu hooks and validates bash syntax.
clean_profile_file() {
    local pfile="$1" bak="$2"
    local bak_file="${bak}/$(basename "$pfile").bak"
    run_cmd cp -a "$pfile" "$bak_file"

    if [ "$DRY_RUN" -eq 1 ]; then
        info "[DRY-RUN] Rimozione sicura hook vm-boot-menu da ${pfile} + verifica bash -n"
        return 0
    fi

    if command -v python3 >/dev/null 2>&1; then
        python3 - "$pfile" <<'PY'
import re, sys
from pathlib import Path

path = Path(sys.argv[1])
lines = path.read_text(encoding="utf-8", errors="ignore").splitlines(keepends=True)

target_re = re.compile(r'(^|[;&\s])/usr/local/bin/vm-boot-menu\.sh\b|\bvm-boot-menu\.sh\b')
oneline_re = re.compile(r'^\s*if\b.*tty1.*\bthen\b.*vm-boot-menu\.sh.*\bfi\b')
if_open_re = re.compile(r'^\s*if\b.*tty1.*\bthen\b')
fi_close_re = re.compile(r'^\s*fi\b')

out = []
i = 0
n = len(lines)
while i < n:
    line = lines[i]
    # Remove standard comment headers placed immediately above legacy tty1 block
    if ("TTY1" in line or "Web GUI" in line) and line.lstrip().startswith("#"):
        if i + 1 < n and ("vm-boot-menu" in "".join(lines[i:i+5])):
            i += 1
            continue
    # Remove single-line if ... tty1 ... then ... vm-boot-menu.sh ... fi
    if oneline_re.search(line):
        i += 1
        continue
    # Inspect multi-line if ... tty1 ... then ... fi blocks
    if if_open_re.search(line):
        j = i + 1
        while j < n and not fi_close_re.match(lines[j]):
            j += 1
        if j < n and fi_close_re.match(lines[j]):
            body = lines[i+1:j]
            has_target = any(target_re.search(b) for b in body)
            if has_target:
                other_cmds = [
                    b for b in body
                    if b.strip() and not b.lstrip().startswith("#") and not target_re.search(b)
                ]
                if not other_cmds:
                    # Entire block only launched vm-boot-menu.sh: drop whole block
                    i = j + 1
                    continue
                else:
                    # Preserve other commands inside the tty1 block
                    out.append(line)
                    for b in body:
                        if not target_re.search(b):
                            out.append(b)
                    out.append(lines[j])
                    i = j + 1
                    continue
    # Remove standalone direct invocations
    if target_re.search(line) and not line.lstrip().startswith("#"):
        i += 1
        continue
    out.append(line)
    i += 1

path.write_text("".join(out), encoding="utf-8")
PY
    else
        # Fallback without python3: comment out matching lines instead of risking broken if/fi syntax
        sed -i '/vm-boot-menu/ s/^/# [disabled-by-install] /' "$pfile"
    fi

    if ! bash -n "$pfile"; then
        err "Sintassi compromessa in ${pfile} dopo pulizia: ripristino dal backup."
        cp -a "$bak_file" "$pfile"
        return 1
    fi

    if ! grep -q '[^[:space:]]' "$pfile"; then
        rm -f "$pfile"
        info "Rimosso file profilo svuotato: ${pfile}"
    else
        info "Hook legacy rimosso da ${pfile} (sintassi verificata)."
    fi
}

# check_legacy_tty_hooks — detects (and with --clean-legacy removes) legacy tty1 autologin and shell hooks.
check_legacy_tty_hooks() {
    local dropin_dir="$LEGACY_DROPIN_DIR"
    local legacy_dropins=()
    local legacy_profiles=()
    local found_items=()
    local f

    if [ -d "$dropin_dir" ]; then
        for f in "$dropin_dir"/*.conf; do
            [ -f "$f" ] || continue
            if grep -q "autologin" "$f" 2>/dev/null; then
                legacy_dropins+=("$f")
                found_items+=("$f")
            fi
        done
    fi

    for f in "${LEGACY_PROFILE_FILES[@]}"; do
        if [ -f "$f" ] && grep -qw "vm-boot-menu" "$f" 2>/dev/null; then
            legacy_profiles+=("$f")
            found_items+=("$f")
        fi
    done

    if [ "${#found_items[@]}" -eq 0 ]; then
        return 0
    fi

    if [ "$CLEAN_LEGACY" -eq 1 ]; then
        local bak="${LEGACY_BACKUP_ROOT}/backup-legacy-tty1-$(date +%F_%H%M%S)"
        run_cmd mkdir -p "$bak"
        for f in "${legacy_dropins[@]}"; do
            run_cmd cp -a "$f" "$bak/"
            run_cmd rm -f "$f"
            info "Rimosso drop-in autologin legacy: ${f} (backup in ${bak})"
        done
        if [ -d "$dropin_dir" ]; then
            run_cmd rmdir --ignore-fail-on-non-empty "$dropin_dir" 2>/dev/null || true
        fi
        for f in "${legacy_profiles[@]}"; do
            clean_profile_file "$f" "$bak"
        done
        run_cmd systemctl daemon-reload
        if [ "$ENABLE_MENU" -eq 0 ]; then
            # Restart getty@tty1 only if currently active (never starts it on nodes without getty)
            run_cmd systemctl try-restart getty@tty1.service 2>/dev/null || true
        fi
    else
        if [ "$ENABLE_MENU" -eq 1 ]; then
            err "Rilevata configurazione legacy su tty1 (${found_items[*]})."
            err "Impossibile abilitare --enable-menu senza --clean-legacy (rischio loop infinito su tty1)."
            return 1
        fi
        warn "Rilevata configurazione legacy su tty1 (${found_items[*]})."
        warn "Rilancia con --clean-legacy per rimuoverla con backup ed evitare conflitti."
    fi
}

# save_getty_state_once — records the original getty@tty1 boot state without overwriting on re-runs.
save_getty_state_once() {
    if [ -f "$GETTY_STATE_FILE" ]; then
        GETTY_ORIG_STATE="$(tr -d '[:space:]' < "$GETTY_STATE_FILE" 2>/dev/null || echo "")"
        return 0
    fi

    local raw state
    raw="$(systemctl is-enabled getty@tty1.service 2>/dev/null || true)"
    case "$raw" in
        enabled|enabled-runtime) state="enabled" ;;
        masked|masked-runtime)   state="masked" ;;
        *)                       state="disabled" ;;
    esac
    GETTY_ORIG_STATE="$state"

    if [ "$DRY_RUN" -eq 1 ]; then
        info "[DRY-RUN] Salvataggio stato originale getty@tty1.service ('${state}') in ${GETTY_STATE_FILE}"
        return 0
    fi

    install -o root -g root -d -m 0755 "$STATE_DIR"
    printf '%s\n' "$state" > "$GETTY_STATE_FILE"
    chmod 0644 "$GETTY_STATE_FILE"
    info "Stato originale getty@tty1.service salvato: ${state}"
}

# restore_getty_state — restores getty@tty1.service to its exact pre-install state.
restore_getty_state() {
    if [ ! -f "$GETTY_STATE_FILE" ]; then
        info "Nessuno stato precedente registrato per getty@tty1.service (configurazione lasciata invariata)."
        return 0
    fi

    local state
    state="$(tr -d '[:space:]' < "$GETTY_STATE_FILE" 2>/dev/null || echo "")"
    case "$state" in
        enabled)
            run_cmd systemctl unmask getty@tty1.service 2>/dev/null || true
            run_cmd systemctl enable getty@tty1.service 2>/dev/null || true
            info "Ripristinato getty@tty1.service allo stato originale: enabled."
            ;;
        masked)
            run_cmd systemctl disable getty@tty1.service 2>/dev/null || true
            run_cmd systemctl mask getty@tty1.service 2>/dev/null || true
            info "Ripristinato getty@tty1.service allo stato originale: masked."
            ;;
        disabled)
            run_cmd systemctl disable getty@tty1.service 2>/dev/null || true
            info "Ripristinato getty@tty1.service allo stato originale: disabled."
            ;;
        *)
            warn "Stato sconosciuto in ${GETTY_STATE_FILE} ('${state}'): getty@tty1.service non modificato."
            ;;
    esac

    run_cmd rm -f "$GETTY_STATE_FILE"
    run_cmd rmdir --ignore-fail-on-non-empty "$STATE_DIR" 2>/dev/null || true
}

# install_units — deploys systemd units and configures tty1 transition cleanly.
install_units() {
    check_legacy_tty_hooks

    install_local_file "$MENU_SERVICE_SRC" "$MENU_SERVICE" 0644
    install_local_file "$AGENT_SERVICE_SRC" "$AGENT_SERVICE" 0644
    install_local_file "$SYNC_SERVICE_SRC" "$SYNC_SERVICE" 0644
    install_local_file "$SYNC_TIMER_SRC" "$SYNC_TIMER" 0644
    run_cmd systemctl daemon-reload

    if [ "$ENABLE_MENU" -eq 1 ]; then
        save_getty_state_once
        if [ "$GETTY_ORIG_STATE" = "enabled" ]; then
            run_cmd systemctl disable getty@tty1.service 2>/dev/null || true
        fi
        run_cmd systemctl enable vm-boot-menu.service
        info "vm-boot-menu.service abilitato per il prossimo riavvio (stato originale getty@tty1: ${GETTY_ORIG_STATE})."
    elif [ "$DISABLE_MENU" -eq 1 ]; then
        run_cmd systemctl disable vm-boot-menu.service 2>/dev/null || true
        restore_getty_state
        info "vm-boot-menu.service disabilitato."
    else
        info "vm-boot-menu.service installato (stato boot invariato; usa --enable-menu o --disable-menu per modificarlo)."
    fi

    if [ "$DISABLE_AGENT" -eq 1 ]; then
        run_cmd systemctl disable --now vm-boot-agent.service 2>/dev/null || true
        info "vm-boot-agent.service disabilitato (--disable-agent)."
    else
        run_cmd systemctl enable vm-boot-agent.service
        run_cmd systemctl restart vm-boot-agent.service
        info "vm-boot-agent.service abilitato e riavviato."
    fi

    run_cmd systemctl enable vm-boot-sync.timer
    run_cmd systemctl restart vm-boot-sync.timer
    info "vm-boot-sync.timer abilitato e riavviato."
}

# lookup_storage_snippets_dir <storage_id> — resolves snippets directory for any PVE file-based storage.
lookup_storage_snippets_dir() {
    local storage="$1"
    local probe_name
    probe_name="$(basename "$HOOKSCRIPT_SRC")"
    [ -n "$storage" ] || return 1

    # 1. Preferred: native Proxmox CLI with a valid volume filename
    if command -v pvesm >/dev/null 2>&1; then
        local probed
        probed="$(pvesm path "${storage}:snippets/${probe_name}" 2>/dev/null || true)"
        if [ -n "$probed" ]; then
            dirname "$probed"
            return 0
        fi
    fi

    # 2. Fallback: parse /etc/pve/storage.cfg (handles dir, btrfs, nfs, cifs, cephfs, glusterfs)
    if [ -f "$STORAGE_CFG" ]; then
        local parsed stype spath
        parsed="$(awk -v s="$storage" '
            { sub(/\r$/, "") }
            /^[A-Za-z0-9_-]+:[ \t]*[^ \t]+/ {
                if (found) exit
                stype=$0; sub(/:.*/, "", stype)
                sid=$0; sub(/^[A-Za-z0-9_-]+:[ \t]*/, "", sid); sub(/[ \t]+$/, "", sid)
                found = (sid == s) ? 1 : 0
                next
            }
            found && /^[[:space:]]+path[[:space:]]+/ {
                spath=$0; sub(/^[[:space:]]*path[[:space:]]+/, "", spath); sub(/[ \t]+$/, "", spath)
            }
            END {
                if (found) printf "%s|%s\n", stype, spath
            }
        ' "$STORAGE_CFG" 2>/dev/null || true)"

        if [ -n "$parsed" ]; then
            stype="${parsed%%|*}"
            spath="${parsed#*|}"
            if [ -n "$spath" ]; then
                printf '%s' "${spath%/}/snippets"
                return 0
            fi
            case "$stype" in
                nfs|cifs|cephfs|glusterfs)
                    printf '%s' "/mnt/pve/${storage}/snippets"
                    return 0
                    ;;
            esac
        fi
    fi

    return 1
}

# resolve_snippets_target — populates RESOLVED_SNIPPETS_DIR and RESOLVED_STORAGE (no subshell).
resolve_snippets_target() {
    RESOLVED_SNIPPETS_DIR=""
    RESOLVED_STORAGE=""

    if [ -n "$SNIPPETS_DIR" ]; then
        RESOLVED_SNIPPETS_DIR="$SNIPPETS_DIR"
        return 0
    fi

    local cfg="$BOOT_CONFIG"
    [ -f "$cfg" ] || cfg="${CONFIG_SRC:-$BOOT_CONFIG_SRC}"

    local hook storage resolved
    hook="$(read_json_hookscript "$cfg")"

    # Priority 1: explicit "<storage>:snippets/<file>" in config
    if [[ "$hook" == *":snippets/"* ]]; then
        storage="${hook%%:*}"
        if resolved="$(lookup_storage_snippets_dir "$storage")"; then
            RESOLVED_STORAGE="$storage"
            RESOLVED_SNIPPETS_DIR="$resolved"
            return 0
        fi
    fi

    # Priority 2: any active PVE storage already supporting 'snippets'
    if command -v pvesm >/dev/null 2>&1; then
        storage="$(pvesm status --content snippets 2>/dev/null | awk 'NR>1 && $3=="active" {print $1; exit}' || true)"
        if [ -n "$storage" ] && resolved="$(lookup_storage_snippets_dir "$storage")"; then
            RESOLVED_STORAGE="$storage"
            RESOLVED_SNIPPETS_DIR="$resolved"
            return 0
        fi
    fi

    # Priority 3: standard Proxmox 'local' storage fallback
    if resolved="$(lookup_storage_snippets_dir "local")"; then
        RESOLVED_STORAGE="local"
        RESOLVED_SNIPPETS_DIR="$resolved"
        return 0
    fi

    return 1
}

# verify_snippets_content — checks that target storage actually allows 'snippets' content in PVE.
verify_snippets_content() {
    local storage="$1"
    [ -n "$storage" ] || return 0
    command -v pvesm >/dev/null 2>&1 || return 0

    local active_snip
    if ! active_snip="$(pvesm status --content snippets 2>/dev/null)"; then
        return 0
    fi

    if ! printf '%s\n' "$active_snip" | awk 'NR>1 {print $1}' | grep -qx "$storage"; then
        warn "Lo storage '${storage}' NON ha il content-type 'snippets' abilitato su Proxmox."
        warn "Abilitalo da Web GUI (Datacenter -> Storage -> ${storage} -> Edit -> Content: Snippets) prima di avviare VM con hookscript."
    fi
}

# install_hookscript — places pin-smt-1to1.sh in the snippet storage (safe on NFS root_squash / CIFS).
install_hookscript() {
    if [ "$NO_SMT" -eq 1 ]; then
        info "Hookscript SMT saltato (--no-smt)."
        return 0
    fi

    if ! resolve_snippets_target; then
        warn "Directory snippet non determinata: hookscript SMT non installato. Usa --snippets-dir <path> per forzare."
        return 0
    fi

    local dst="${RESOLVED_SNIPPETS_DIR%/}/$(basename "$HOOKSCRIPT_SRC")"
    # Avoid hard -o/-g failure on NFS root_squash or CIFS mounts; chown is best-effort.
    run_cmd install -D -m 0755 "$HOOKSCRIPT_SRC" "$dst"
    if [ "$DRY_RUN" -eq 0 ]; then
        chown root:root "$dst" 2>/dev/null || true
    fi
    info "Installato ${dst} (0755)${RESOLVED_STORAGE:+ [storage: ${RESOLVED_STORAGE}]}"
    verify_snippets_content "$RESOLVED_STORAGE"
}

# do_install — full installation sequence.
do_install() {
    if [ "$(id -u)" -ne 0 ] && [ "$DRY_RUN" -eq 0 ]; then
        err "Richiedi root per installare in ${BIN_DIR} e ${SYSTEMD_DIR}."
        return 1
    fi

    info "=== Installazione piano host Proxmox ==="
    preflight_install
    install_local_file "$BOOT_SCRIPT_SRC" "$BOOT_SCRIPT" 0755
    install_config
    install_units
    install_hookscript

    if [ "$DRY_RUN" -eq 1 ] || [ -x "$BOOT_SCRIPT" ]; then
        info "Validazione configurazione (--test)..."
        run_cmd "$BOOT_SCRIPT" --test </dev/null || warn "Il test di configurazione ha segnalato avvisi: controlla ${BOOT_CONFIG}."
    fi

    if [ "$NO_SYNC" -eq 0 ] && { [ "$DRY_RUN" -eq 1 ] || [ -x "$BOOT_SCRIPT" ]; }; then
        if [ "$CONFIG_CREATED_FROM_TEMPLATE" -eq 1 ]; then
            warn "Push-Sync iniziale saltato perché ${BOOT_CONFIG} è stata appena creata da template. Esegui '${BOOT_SCRIPT} --sync' dopo la configurazione."
        else
            info "Push-Sync iniziale del catalogo..."
            run_cmd "$BOOT_SCRIPT" --sync </dev/null || warn "Push-Sync iniziale non riuscito (la Web App potrebbe non essere raggiungibile ora; il timer riproverà automaticamente)."
        fi
    fi

    info "=== Installazione completata ==="
}

# do_uninstall — reverses the installation cleanly and restores original getty@tty1 state.
do_uninstall() {
    if [ "$(id -u)" -ne 0 ] && [ "$DRY_RUN" -eq 0 ]; then
        err "Richiedi root per rimuovere unit e script di sistema."
        return 1
    fi

    info "=== Disinstallazione piano host Proxmox ==="
    run_cmd systemctl disable --now vm-boot-sync.timer 2>/dev/null || true
    run_cmd systemctl stop vm-boot-sync.service 2>/dev/null || true
    run_cmd systemctl disable --now vm-boot-agent.service 2>/dev/null || true
    run_cmd systemctl disable --now vm-boot-menu.service 2>/dev/null || true

    restore_getty_state

    local u
    for u in "$MENU_SERVICE" "$AGENT_SERVICE" "$SYNC_SERVICE" "$SYNC_TIMER"; do
        if [ -f "$u" ]; then
            run_cmd rm -f "$u"
            info "Rimossa ${u}"
        fi
    done
    run_cmd systemctl daemon-reload
    run_cmd systemctl reset-failed 2>/dev/null || true

    if resolve_snippets_target; then
        local dst="${RESOLVED_SNIPPETS_DIR%/}/$(basename "$HOOKSCRIPT_SRC")"
        if [ -f "$dst" ]; then
            run_cmd rm -f "$dst"
            info "Rimosso ${dst}"
        fi
    fi

    if [ -f "$BOOT_SCRIPT" ]; then
        run_cmd rm -f "$BOOT_SCRIPT"
        info "Rimosso ${BOOT_SCRIPT}"
    fi

    if [ "$PURGE_CONFIG" -eq 1 ]; then
        if [ -f "$BOOT_CONFIG" ]; then
            run_cmd rm -f "$BOOT_CONFIG"
            info "Rimossa config ${BOOT_CONFIG}"
        fi
    else
        warn "Config preservata: ${BOOT_CONFIG} (usa --purge-config per rimuoverla)."
    fi

    info "=== Disinstallazione completata ==="
}

# --- Main dispatch -----------------------------------------
if [ "$UNINSTALL" -eq 1 ]; then
    do_uninstall
else
    do_install
fi