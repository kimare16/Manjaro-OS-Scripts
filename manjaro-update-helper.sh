#!/usr/bin/env bash

set -u
set -o pipefail

# =========================================================
# Configuração
# =========================================================
BASE_DIR="/home/luisr/scripts/manjaro_update"
STATE_DIR="${BASE_DIR}/state"
LOG_DIR="${BASE_DIR}/logs"
LOCK_DIR="${BASE_DIR}/lock"

STATE_FILE="${STATE_DIR}/manjaro-update-helper.state"
DRYRUN_STATE_FILE="${STATE_DIR}/manjaro-update-helper.state.dryrun"
LOCK_FILE="${LOCK_DIR}/manjaro-update-helper.lock"

TODAY="$(date +%d-%m-%Y)"
NOW="$(date +%F_%H-%M-%S)"

DRYRUN_LOG="${LOG_DIR}/manjaro-update-dryrun-${NOW}.txt"
LOG_FILE="${LOG_DIR}/manjaro-update-${NOW}.log"

PRE_COMMENT="Estado pré-update: antes do update de ${TODAY}"
POST_COMMENT="Estado estável pós-update: validação concluída em ${TODAY}"

MIN_ROOT_FREE_GB=5
NETWORK_TEST_HOST="1.1.1.1"

LOG_RETENTION_DAYS=30
STATE_BACKUP_RETENTION_DAYS=30

# =========================================================
# Variáveis globais
# =========================================================
DRY_RUN=0
NEEDS_REBOOT=0
SENSITIVE_LIST=""
VALIDATION_OK=0

ACTIVE_STATE_FILE="$STATE_FILE"

STATE_DATE=""
STATE_PRE_COMMENT=""
STATE_POST_COMMENT=""
STATE_PRE_SNAPSHOT_ID=""
STATE_NEEDS_REBOOT=""
STATE_SENSITIVE_LIST=""

# =========================================================
# Directorias e logging
# =========================================================
ensure_directories() {
    mkdir -p "$BASE_DIR" "$STATE_DIR" "$LOG_DIR" "$LOCK_DIR"

    local dir
    for dir in "$BASE_DIR" "$STATE_DIR" "$LOG_DIR" "$LOCK_DIR"; do
        if [[ ! -d "$dir" ]]; then
            printf '[ERR]  A directoria não existe e não foi possível criá-la: %s\n' "$dir" >&2
            exit 1
        fi

        if [[ ! -w "$dir" ]]; then
            printf '[ERR]  A directoria não tem permissões de escrita: %s\n' "$dir" >&2
            exit 1
        fi
    done
}

log_line() {
    local line="$1"
    printf '%s\n' "$line" >> "$LOG_FILE"
}

msg()  { echo -e "\n[INFO] $*"; log_line "[INFO] $*"; }
ok()   { echo -e "[OK]   $*"; log_line "[OK]   $*"; }
warn() { echo -e "[WARN] $*"; log_line "[WARN] $*"; }
err()  { echo -e "[ERR]  $*"; log_line "[ERR]  $*"; }

log_dryrun() {
    local line="$1"
    echo "$line" | tee -a "$DRYRUN_LOG" >/dev/null
    log_line "$line"
}

# =========================================================
# Utilitários
# =========================================================
require_cmd() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        err "Comando não encontrado: $cmd"
        exit 1
    fi
}

confirm() {
    local prompt="$1"
    local answer
    read -r -p "$prompt [s/N]: " answer
    [[ "$answer" =~ ^([sS]|[sS][iI][mM])$ ]]
}

run_cmd() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia correr: $*"
        return 0
    fi

    "$@"
}

retry_or_continue() {
    local step_name="$1"
    local retry

    while true; do
        echo
        read -r -p "O passo '${step_name}' falhou. Queres tentar novamente? [s/N]: " retry
        case "$retry" in
            s|S|sim|SIM|Sim) return 0 ;;
            *) return 1 ;;
        esac
    done
}

run_step_with_retry() {
    local step_name="$1"
    shift

    while true; do
        if "$@"; then
            ok "${step_name} concluído."
            return 0
        fi

        err "${step_name} falhou."
        if retry_or_continue "$step_name"; then
            continue
        else
            warn "A continuar sem concluir: ${step_name}"
            return 1
        fi
    done
}

set_active_state_file() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        ACTIVE_STATE_FILE="$DRYRUN_STATE_FILE"
    else
        ACTIVE_STATE_FILE="$STATE_FILE"
    fi
}

# =========================================================
# Housekeeping
# =========================================================
auto_housekeeping() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia fazer housekeeping automático em logs e backups de state."
        return 0
    fi

    find "$LOG_DIR" -type f \( -name "*.log" -o -name "*.txt" \) -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
    find "$STATE_DIR" -type f -name "*.bak-*" -mtime +"$STATE_BACKUP_RETENTION_DAYS" -delete 2>/dev/null || true
}

manual_housekeeping() {
    msg "Housekeeping manual"

    echo "1) Ver o que seria apagado"
    echo "2) Limpar agora"
    echo "0) Voltar"

    local subopt
    read -r -p "Escolhe uma opção: " subopt

    case "$subopt" in
        1)
            msg "Ficheiros de log antigos (> ${LOG_RETENTION_DAYS} dias):"
            find "$LOG_DIR" -type f \( -name "*.log" -o -name "*.txt" \) -mtime +"$LOG_RETENTION_DAYS" -print 2>/dev/null || true

            msg "Backups de state antigos (> ${STATE_BACKUP_RETENTION_DAYS} dias):"
            find "$STATE_DIR" -type f -name "*.bak-*" -mtime +"$STATE_BACKUP_RETENTION_DAYS" -print 2>/dev/null || true
            ;;
        2)
            if confirm "Queres limpar logs antigos e backups antigos de state?"; then
                if [[ "$DRY_RUN" -eq 1 ]]; then
                    log_dryrun "[DRY RUN] Ia limpar logs antigos e backups antigos de state."
                else
                    find "$LOG_DIR" -type f \( -name "*.log" -o -name "*.txt" \) -mtime +"$LOG_RETENTION_DAYS" -delete 2>/dev/null || true
                    find "$STATE_DIR" -type f -name "*.bak-*" -mtime +"$STATE_BACKUP_RETENTION_DAYS" -delete 2>/dev/null || true
                    ok "Housekeeping manual concluído."
                fi
            else
                warn "Housekeeping manual cancelado."
            fi
            ;;
        0)
            ;;
        *)
            warn "Opção inválida."
            ;;
    esac
}

# =========================================================
# Lock file
# =========================================================
acquire_lock() {
    if [[ -f "$LOCK_FILE" ]]; then
        err "Já existe um lock file: ${LOCK_FILE}"
        err "Parece haver outra execução em curso, ou uma execução anterior terminou mal."
        err "Valida manualmente e remove o lock se tiver ficado preso."
        exit 1
    fi

    echo "$$" > "$LOCK_FILE"
    ok "Lock adquirido: ${LOCK_FILE}"
}

release_lock() {
    if [[ -f "$LOCK_FILE" ]]; then
        rm -f "$LOCK_FILE"
        ok "Lock libertado."
    fi
}

cleanup_on_exit() {
    release_lock
}
trap cleanup_on_exit EXIT

# =========================================================
# Dependências e checks base
# =========================================================
check_dependencies() {
    require_cmd pacman
    require_cmd sudo
    require_cmd awk
    require_cmd grep
    require_cmd sed
    require_cmd df
    require_cmd ping
    require_cmd find

    if ! command -v timeshift >/dev/null 2>&1; then
        warn "timeshift não encontrado. As opções com snapshot não vão funcionar."
    fi

    if ! command -v pacman-mirrors >/dev/null 2>&1; then
        warn "pacman-mirrors não encontrado. O passo de mirrors será ignorado."
    fi

    if ! command -v yay >/dev/null 2>&1; then
        warn "yay não encontrado. O passo AUR será ignorado."
    fi

    if ! command -v flatpak >/dev/null 2>&1; then
        warn "flatpak não encontrado. O passo Flatpak será ignorado."
    fi

    if ! command -v paccache >/dev/null 2>&1; then
        warn "paccache não encontrado. A limpeza de cache será ignorada."
    fi
}

check_sudo() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia validar sudo com: sudo -v"
        ok "Validação sudo simulada em dry run."
        return 0
    fi

    sudo -v || {
        err "Não foi possível validar sudo."
        exit 1
    }

    ok "Sudo validado."
}

check_timeshift_ready() {
    msg "A validar se o Timeshift está operacional..."

    if ! command -v timeshift >/dev/null 2>&1; then
        err "timeshift não encontrado."
        return 1
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia validar Timeshift com: sudo timeshift --list"
        ok "Validação do Timeshift simulada em dry run."
        return 0
    fi

    if ! sudo timeshift --list >/dev/null 2>&1; then
        err "O Timeshift não parece estar pronto/configurado."
        err "Valida o destino, permissões e configuração antes de continuar."
        return 1
    fi

    ok "Timeshift operacional."
    return 0
}

check_pacman_lock() {
    local pacman_lock="/var/lib/pacman/db.lck"

    msg "A validar se o pacman está livre..."

    if [[ -f "$pacman_lock" ]]; then
        err "Foi detectado lock do pacman: ${pacman_lock}"
        err "Fecha qualquer gestor de software/actualização em curso antes de continuar."
        return 1
    fi

    ok "Sem lock do pacman."
    return 0
}

check_network() {
    msg "A validar conectividade de rede..."

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia testar rede com: ping -c 1 -W 2 ${NETWORK_TEST_HOST}"
        ok "Validação de rede simulada em dry run."
        return 0
    fi

    if ping -c 1 -W 2 "$NETWORK_TEST_HOST" >/dev/null 2>&1; then
        ok "Rede OK."
        return 0
    fi

    err "Sem conectividade de rede para ${NETWORK_TEST_HOST}."
    return 1
}

check_disk_space() {
    msg "A validar espaço livre em disco..."

    local avail_kb avail_gb
    avail_kb="$(df --output=avail / | tail -n 1 | awk '{print $1}')"
    avail_gb="$(( avail_kb / 1024 / 1024 ))"

    if [[ "$avail_gb" -lt "$MIN_ROOT_FREE_GB" ]]; then
        err "Espaço livre em / insuficiente: ${avail_gb} GB"
        err "Mínimo recomendado: ${MIN_ROOT_FREE_GB} GB"
        return 1
    fi

    ok "Espaço livre em /: ${avail_gb} GB"
    return 0
}

# =========================================================
# State file seguro
# =========================================================
backup_state_if_exists() {
    if [[ -f "$ACTIVE_STATE_FILE" ]]; then
        local backup_file="${ACTIVE_STATE_FILE}.bak-${NOW}"

        if [[ "$DRY_RUN" -eq 1 ]]; then
            log_dryrun "[DRY RUN] Ia criar backup do state file: ${backup_file}"
            return 0
        fi

        cp -f "$ACTIVE_STATE_FILE" "$backup_file"
        ok "Backup do state file criado: ${backup_file}"
    fi
}

save_state() {
    local pre_snapshot_id="$1"

    backup_state_if_exists

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia guardar state file em: ${ACTIVE_STATE_FILE}"
    fi

    {
        printf 'DATE=%s\n' "$TODAY"
        printf 'PRE_COMMENT=%s\n' "$PRE_COMMENT"
        printf 'POST_COMMENT=%s\n' "$POST_COMMENT"
        printf 'PRE_SNAPSHOT_ID=%s\n' "$pre_snapshot_id"
        printf 'NEEDS_REBOOT=%s\n' "$NEEDS_REBOOT"
        printf 'SENSITIVE_LIST=%s\n' "$SENSITIVE_LIST"
    } > "$ACTIVE_STATE_FILE"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] State file de simulação criado: ${ACTIVE_STATE_FILE}"
    else
        ok "State file guardado em: ${ACTIVE_STATE_FILE}"
    fi
}

validate_state_key() {
    local key="$1"
    case "$key" in
        DATE|PRE_COMMENT|POST_COMMENT|PRE_SNAPSHOT_ID|NEEDS_REBOOT|SENSITIVE_LIST) return 0 ;;
        *) return 1 ;;
    esac
}

load_state() {
    if [[ ! -f "$ACTIVE_STATE_FILE" ]]; then
        err "State file não encontrado: ${ACTIVE_STATE_FILE}"
        return 1
    fi

    STATE_DATE=""
    STATE_PRE_COMMENT=""
    STATE_POST_COMMENT=""
    STATE_PRE_SNAPSHOT_ID=""
    STATE_NEEDS_REBOOT=""
    STATE_SENSITIVE_LIST=""

    while IFS='=' read -r key value; do
        [[ -z "$key" ]] && continue
        validate_state_key "$key" || {
            err "Chave inesperada no state file: ${key}"
            return 1
        }

        case "$key" in
            DATE) STATE_DATE="$value" ;;
            PRE_COMMENT) STATE_PRE_COMMENT="$value" ;;
            POST_COMMENT) STATE_POST_COMMENT="$value" ;;
            PRE_SNAPSHOT_ID) STATE_PRE_SNAPSHOT_ID="$value" ;;
            NEEDS_REBOOT) STATE_NEEDS_REBOOT="$value" ;;
            SENSITIVE_LIST) STATE_SENSITIVE_LIST="$value" ;;
        esac
    done < "$ACTIVE_STATE_FILE"

    if [[ -z "$STATE_DATE" || -z "$STATE_PRE_COMMENT" || -z "$STATE_POST_COMMENT" || -z "$STATE_PRE_SNAPSHOT_ID" ]]; then
        err "State file incompleto ou inválido."
        return 1
    fi

    ok "State file carregado com sucesso."
    return 0
}

clear_state() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia apagar state file: ${ACTIVE_STATE_FILE}"
        rm -f "$ACTIVE_STATE_FILE"
        ok "State file dry run apagado."
        return 0
    fi

    if [[ -f "$ACTIVE_STATE_FILE" ]]; then
        rm -f "$ACTIVE_STATE_FILE"
        ok "State file apagado."
    fi
}

# =========================================================
# Inventário de updates
# =========================================================
get_pending_pacman_updates() {
    pacman -Qu 2>/dev/null || true
}

get_pending_aur_updates() {
    if command -v yay >/dev/null 2>&1; then
        yay -Qua 2>/dev/null || true
    fi
}

get_pending_flatpak_updates() {
    if command -v flatpak >/dev/null 2>&1; then
        flatpak remote-ls --updates 2>/dev/null || true
    fi
}

log_pending_updates_inventory() {
    local pacman_updates aur_updates flatpak_updates

    msg "A recolher inventário de updates pendentes para log..."

    pacman_updates="$(get_pending_pacman_updates)"
    aur_updates="$(get_pending_aur_updates)"
    flatpak_updates="$(get_pending_flatpak_updates)"

    msg "Inventário de updates pendentes: PACMAN"
    if [[ -n "$pacman_updates" ]]; then
        echo "$pacman_updates"
        log_line "$pacman_updates"
    else
        echo "Sem updates pendentes no pacman."
        log_line "Sem updates pendentes no pacman."
    fi

    msg "Inventário de updates pendentes: AUR"
    if command -v yay >/dev/null 2>&1; then
        if [[ -n "$aur_updates" ]]; then
            echo "$aur_updates"
            log_line "$aur_updates"
        else
            echo "Sem updates pendentes no AUR."
            log_line "Sem updates pendentes no AUR."
        fi
    else
        echo "yay não encontrado. Inventário AUR ignorado."
        log_line "yay não encontrado. Inventário AUR ignorado."
    fi

    msg "Inventário de updates pendentes: FLATPAK"
    if command -v flatpak >/dev/null 2>&1; then
        if [[ -n "$flatpak_updates" ]]; then
            echo "$flatpak_updates"
            log_line "$flatpak_updates"
        else
            echo "Sem updates pendentes nos Flatpaks."
            log_line "Sem updates pendentes nos Flatpaks."
        fi
    else
        echo "flatpak não encontrado. Inventário Flatpak ignorado."
        log_line "flatpak não encontrado. Inventário Flatpak ignorado."
    fi
}

# =========================================================
# Deteção de updates sensíveis
# =========================================================
collect_pending_updates() {
    local pacman_updates=""
    local aur_updates=""

    pacman_updates="$(get_pending_pacman_updates)"

    if command -v yay >/dev/null 2>&1; then
        aur_updates="$(get_pending_aur_updates)"
    fi

    printf "%s\n%s\n" "$pacman_updates" "$aur_updates" | sed '/^$/d'
}

detect_sensitive_updates() {
    local pending_updates sensitive_matches

    msg "A analisar updates pendentes para componentes sensíveis..."

    pending_updates="$(collect_pending_updates)"

    if [[ -z "$pending_updates" ]]; then
        NEEDS_REBOOT=0
        SENSITIVE_LIST=""
        ok "Não foram encontrados updates pendentes no pacman/AUR para análise."
        return 0
    fi

    sensitive_matches="$(
        echo "$pending_updates" |
        awk '{print $1}' |
        grep -Ei '^(linux([0-9]+)?|linux-firmware|nvidia|nvidia-utils|lib32-nvidia-utils|mhwd-nvidia|opencl-nvidia|grub|grub-theme-manjaro|efibootmgr|os-prober|mkinitcpio|systemd)$' \
        || true
    )"

    if [[ -n "$sensitive_matches" ]]; then
        NEEDS_REBOOT=1
        SENSITIVE_LIST="$(echo "$sensitive_matches" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
        warn "Foram detectados updates sensíveis: ${SENSITIVE_LIST}"
    else
        NEEDS_REBOOT=0
        SENSITIVE_LIST=""
        ok "Não foram detectados updates sensíveis."
    fi
}

# =========================================================
# Timeshift
# =========================================================
create_snapshot() {
    local comment="$1"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia criar snapshot Timeshift com comentário: ${comment}"
        return 0
    fi

    msg "A criar snapshot Timeshift com comentário: ${comment}"
    sudo timeshift --create --comments "$comment" --tags D
}

get_snapshot_id_by_comment() {
    local comment="$1"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        printf '%s\n' "DRYRUN-SNAPSHOT-ID"
        return 0
    fi

    sudo timeshift --list | awk -v c="$comment" '
        $0 ~ c { print $3 }
    ' | tail -n 1
}

delete_snapshot_by_id() {
    local snapshot_id="$1"

    if [[ -z "$snapshot_id" ]]; then
        err "Snapshot ID vazio."
        return 1
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia apagar snapshot Timeshift com ID: ${snapshot_id}"
        return 0
    fi

    msg "A apagar snapshot com ID: ${snapshot_id}"
    sudo timeshift --delete --snapshot "$snapshot_id"
}

list_snapshots() {
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia listar snapshots com: sudo timeshift --list"
        ok "Listagem de snapshots simulada em dry run."
        return 0
    fi

    if ! command -v timeshift >/dev/null 2>&1; then
        err "timeshift não encontrado."
        return 1
    fi

    sudo timeshift --list
}

# =========================================================
# Ver último log
# =========================================================
view_latest_log() {
    local latest_log=""

    latest_log="$(find "$LOG_DIR" -maxdepth 1 -type f \( -name "*.log" -o -name "*.txt" \) | sort | tail -n 1)"

    if [[ -z "$latest_log" ]]; then
        warn "Não foi encontrado nenhum log em ${LOG_DIR}"
        return 0
    fi

    msg "A abrir o log mais recente: ${latest_log}"

    if command -v less >/dev/null 2>&1; then
        less "$latest_log"
    else
        cat "$latest_log"
    fi
}

# =========================================================
# Updates
# =========================================================
refresh_mirrors() {
    if ! command -v pacman-mirrors >/dev/null 2>&1; then
        warn "pacman-mirrors não encontrado. A saltar."
        return 0
    fi

    msg "A actualizar mirrors..."
    run_cmd sudo pacman-mirrors --fasttrack
}

update_pacman_system() {
    msg "A actualizar sistema oficial com pacman..."
    run_cmd sudo pacman -Syu
}

update_pacman_system_no_confirm() {
    msg "A actualizar sistema oficial com pacman sem confirmação manual..."
    run_cmd sudo pacman -Syu --noconfirm
}

update_aur() {
    if ! command -v yay >/dev/null 2>&1; then
        warn "yay não encontrado. A saltar AUR."
        return 0
    fi

    msg "A actualizar pacotes AUR com yay..."
    run_cmd yay -Sua --noconfirm
}

update_flatpaks() {
    if ! command -v flatpak >/dev/null 2>&1; then
        warn "flatpak não encontrado. A saltar Flatpaks."
        return 0
    fi

    msg "A actualizar Flatpaks..."
    run_cmd flatpak update -y
}

cleanup_cache() {
    if ! command -v paccache >/dev/null 2>&1; then
        warn "paccache não encontrado. A saltar limpeza de cache."
        return 0
    fi

    msg "A limpar cache antiga do pacman..."
    run_cmd sudo paccache -r
}

run_all_updates() {
    run_step_with_retry "Actualizar mirrors" refresh_mirrors
    run_step_with_retry "Actualizar sistema pacman" update_pacman_system_no_confirm
    run_step_with_retry "Actualizar AUR" update_aur
    run_step_with_retry "Actualizar Flatpaks" update_flatpaks
    run_step_with_retry "Limpar cache" cleanup_cache
}

run_package_manager_updates_only() {
    msg "Fluxo: SÓ PACKAGE MANAGER / REPOSITORIES"
    msg "Este modo actualiza apenas pacotes oficiais dos repositórios Manjaro via pacman."
    msg "Não actualiza AUR nem Flatpak. Não cria snapshots Timeshift."
    msg "Log desta execução: ${LOG_FILE}"

    run_preflight_checks_light || {
        err "Pré-checks falharam. A abortar por segurança."
        exit 1
    }

    log_pending_updates_inventory
    detect_sensitive_updates

    if [[ "$NEEDS_REBOOT" -eq 1 ]]; then
        warn "Foram detectados updates sensíveis: ${SENSITIVE_LIST}"
        warn "Depois do update poderá ser recomendado reiniciar."
    fi

    run_step_with_retry "Actualizar mirrors" refresh_mirrors
    run_step_with_retry "Actualizar sistema pacman" update_pacman_system

    echo
    check_pending_pacman_updates || true

    if [[ "$NEEDS_REBOOT" -eq 1 ]]; then
        echo
        if confirm "Foram detectados updates sensíveis. Queres reiniciar agora?"; then
            msg "A reiniciar o sistema..."
            sudo reboot
        else
            warn "Reinício adiado manualmente."
        fi
    fi
}

# =========================================================
# Validação final
# =========================================================
check_pending_pacman_updates() {
    local pending
    pending="$(get_pending_pacman_updates)"

    if [[ -n "$pending" ]]; then
        warn "Ainda existem updates pendentes no pacman:"
        echo "$pending"
        log_line "$pending"
        return 1
    fi

    ok "Sem updates pendentes no pacman."
    return 0
}

check_pending_aur_updates() {
    if ! command -v yay >/dev/null 2>&1; then
        warn "yay não encontrado. Validação AUR ignorada."
        return 0
    fi

    local pending
    pending="$(get_pending_aur_updates)"

    if [[ -n "$pending" ]]; then
        warn "Ainda existem updates pendentes no AUR:"
        echo "$pending"
        log_line "$pending"
        return 1
    fi

    ok "Sem updates pendentes no AUR."
    return 0
}

check_pending_flatpak_updates() {
    if ! command -v flatpak >/dev/null 2>&1; then
        warn "flatpak não encontrado. Validação Flatpak ignorada."
        return 0
    fi

    local pending
    pending="$(get_pending_flatpak_updates)"

    if [[ -n "$pending" ]]; then
        warn "Ainda existem updates pendentes nos Flatpaks:"
        echo "$pending"
        log_line "$pending"
        return 1
    fi

    ok "Sem updates pendentes nos Flatpaks."
    return 0
}

validate_all_updates() {
    local failed=0

    msg "A validar se todos os updates foram aplicados..."

    check_pending_pacman_updates || failed=1
    check_pending_aur_updates || failed=1
    check_pending_flatpak_updates || failed=1

    if [[ "$failed" -eq 0 ]]; then
        VALIDATION_OK=1
        ok "Validação final concluída: tudo actualizado."
        return 0
    fi

    VALIDATION_OK=0
    warn "Ainda existem updates pendentes."
    return 1
}

# =========================================================
# Pré-checks
# =========================================================
run_preflight_checks() {
    check_timeshift_ready || return 1
    check_pacman_lock || return 1
    check_network || return 1
    check_disk_space || return 1
    return 0
}

run_preflight_checks_light() {
    check_pacman_lock || return 1
    check_network || return 1
    check_disk_space || return 1
    return 0
}

# =========================================================
# Fluxos
# =========================================================
before_update_flow() {
    local pre_snapshot_id=""

    msg "Fluxo: ANTES do update"
    msg "Log desta execução: ${LOG_FILE}"

    run_preflight_checks || {
        err "Pré-checks falharam. A abortar por segurança."
        exit 1
    }

    log_pending_updates_inventory
    detect_sensitive_updates

    if [[ "$NEEDS_REBOOT" -eq 1 ]]; then
        warn "Este ciclo inclui updates sensíveis e deverá terminar com reboot."
    fi

    if ! run_step_with_retry "Criar snapshot pré-update" create_snapshot "$PRE_COMMENT"; then
        err "Falhou a criação da snapshot pré-update. Não será feito qualquer update."
        exit 1
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        pre_snapshot_id="DRYRUN-SNAPSHOT-ID"
        log_dryrun "[DRY RUN] Ia obter ID da snapshot pré-update pelo comentário: ${PRE_COMMENT}"
    else
        pre_snapshot_id="$(get_snapshot_id_by_comment "$PRE_COMMENT")"
        if [[ -z "$pre_snapshot_id" ]]; then
            err "Não foi possível obter o ID da snapshot pré-update."
            err "A abortar por segurança."
            exit 1
        fi
        ok "Snapshot pré-update identificada com ID: ${pre_snapshot_id}"
    fi

    save_state "$pre_snapshot_id"

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia esperar 10 segundos antes de começar os updates."
    else
        msg "Aguardando 10 segundos antes de iniciar os updates..."
        sleep 10
    fi

    run_all_updates

    echo
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia perguntar ao utilizador se quer reiniciar."
        log_dryrun "[DRY RUN] Se confirmado, ia correr: sudo reboot"
        ok "Dry run concluído. Logs:"
        ok " - Dry run: ${DRYRUN_LOG}"
        ok " - Execução: ${LOG_FILE}"
        ok " - State file dry run: ${DRYRUN_STATE_FILE}"
        return 0
    fi

    if [[ "$NEEDS_REBOOT" -eq 1 ]]; then
        warn "Foram detectados updates sensíveis: ${SENSITIVE_LIST}"
    fi

    if confirm "Queres reiniciar agora?"; then
        msg "A reiniciar o sistema..."
        sudo reboot
    else
        warn "Reinício adiado manualmente."
        warn "Depois do reboot, volta a correr o script e escolhe a opção 2."
    fi
}

after_update_flow() {
    msg "Fluxo: DEPOIS do update"
    msg "Log desta execução: ${LOG_FILE}"

    if ! load_state; then
        err "Não foi possível carregar o state file. A abortar."
        exit 1
    fi

    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] Ia ler state file: ${ACTIVE_STATE_FILE}"
        log_dryrun "[DRY RUN] PRE_SNAPSHOT_ID=${STATE_PRE_SNAPSHOT_ID}"
    fi

    validate_all_updates || true

    if ! run_step_with_retry "Criar snapshot pós-update" create_snapshot "$STATE_POST_COMMENT"; then
        err "Falhou a criação da snapshot pós-update."
        exit 1
    fi

    if [[ "$VALIDATION_OK" -ne 1 ]]; then
        warn "Como a validação final não ficou limpa, a snapshot pré-update será mantida por segurança."
        warn "O state file também será mantido."
        return 0
    fi

    echo
    if [[ "$DRY_RUN" -eq 1 ]]; then
        log_dryrun "[DRY RUN] A validação final ficou OK, por isso podia ser proposto apagar a snapshot pré-update."
        log_dryrun "[DRY RUN] Ia perguntar se quer apagar a snapshot pré-update."
        log_dryrun "[DRY RUN] Ia apagar snapshot ID: ${STATE_PRE_SNAPSHOT_ID}"
        log_dryrun "[DRY RUN] Ia apagar state file: ${ACTIVE_STATE_FILE}"
        ok "Dry run concluído. Logs:"
        ok " - Dry run: ${DRYRUN_LOG}"
        ok " - Execução: ${LOG_FILE}"
        return 0
    fi

    if confirm "A validação final está limpa. Queres apagar a snapshot de pré-update?"; then
        if delete_snapshot_by_id "$STATE_PRE_SNAPSHOT_ID"; then
            ok "Snapshot pré-update apagada."
            clear_state
        else
            err "Não foi possível apagar a snapshot pré-update."
            warn "O state file foi mantido para permitires nova tentativa."
        fi
    else
        warn "Snapshot pré-update mantida."
        warn "O state file foi mantido para futura decisão."
    fi
}

# =========================================================
# Menu
# =========================================================
show_menu() {
    echo
    echo "=================================================="
    echo "           Manjaro Update Helper"
    echo "=================================================="
    echo "1) Antes do update completo com Timeshift"
    echo "2) Depois do update completo com Timeshift"
    echo "3) Dry run - Antes do update completo"
    echo "4) Dry run - Depois do update completo"
    echo "5) Listar snapshots Timeshift"
    echo "6) Housekeeping"
    echo "7) Ver último log"
    echo "8) Só Package Manager / Repositories (pacman)"
    echo "0) Sair"
    echo "=================================================="
}

main() {
    ensure_directories
    auto_housekeeping
    set_active_state_file
    check_dependencies
    acquire_lock
    check_sudo

    while true; do
        DRY_RUN=0
        set_active_state_file
        show_menu
        read -r -p "Escolhe uma opção: " option

        case "$option" in
            1)
                DRY_RUN=0
                set_active_state_file
                before_update_flow
                break
                ;;
            2)
                DRY_RUN=0
                set_active_state_file
                after_update_flow
                break
                ;;
            3)
                DRY_RUN=1
                set_active_state_file
                before_update_flow
                break
                ;;
            4)
                DRY_RUN=1
                set_active_state_file
                after_update_flow
                break
                ;;
            5)
                DRY_RUN=0
                set_active_state_file
                list_snapshots
                ;;
            6)
                DRY_RUN=0
                set_active_state_file
                manual_housekeeping
                ;;
            7)
                DRY_RUN=0
                set_active_state_file
                view_latest_log
                ;;
            8)
                DRY_RUN=0
                set_active_state_file
                run_package_manager_updates_only
                break
                ;;
            0)
                msg "A sair."
                exit 0
                ;;
            *)
                warn "Opção inválida."
                ;;
        esac
    done
}

main
