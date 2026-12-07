#!/usr/bin/env bash
# ==============================================================================
# Script de despliegue seguro con autodetección para Odoo 19 (Jilanquiri SAC) en AWS EC2
#
# En tu PC local solo necesitas configurar en scripts/deploy_ec2.env:
#   EC2_HOST="TU_IP_PUBLICA_DE_AWS"
#   EC2_USER="ubuntu"
#   EC2_SSH_KEY="/ruta/a/tu-llave.pem"
#
# Todo lo demás (servicio Odoo, odoo-bin, python, odoo.conf, custom_addons,
# usuario y base de datos PostgreSQL) se autodetecta automáticamente en EC2.
#
# Modos:
#   ./scripts/deploy_ec2.sh --remote [--sync] [--dry-run]
#   ./scripts/deploy_ec2.sh --on-ec2 [--no-git-pull] [--dry-run]
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${SCRIPT_DIR}/deploy_ec2.env"

MODE=""
DRY_RUN=false
FORCE_SYNC=false
NO_GIT_PULL=false
CLI_DB_NAME=""

usage() {
    cat <<EOF
Uso: $0 (--remote | --on-ec2) [--db NOMBRE_BD | --all-dbs] [--sync] [--dry-run] [--env RUTA_ENV]

Modos:
  --remote       Desde tu PC local: se conecta por SSH a EC2, autodetecta la
                 carpeta custom_addons, actualiza el código y ejecuta --on-ec2.
  --on-ec2       Ejecuta respaldo, validación SQL de campos x_*, y actualización/
                 instalación automática de módulos dentro del servidor EC2.

Opciones:
  --db NOMBRE    Especifica una BD o varias separadas por coma (ej. --db bd1,bd2).
  --all-dbs      Actualiza todas las bases de datos Odoo encontradas en EC2.
  --sync         (Con --remote) Sube los módulos locales directo por SSH/rsync
                 sin necesidad de hacer git push/pull desde GitHub.
  --no-git-pull  (Con --on-ec2) Omite git pull (usado automáticamente con --sync).
  --dry-run      Solo autodetecta y muestra el plan sin modificar nada.
  --env RUTA     Usa un archivo .env alternativo (por defecto scripts/deploy_ec2.env).
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --on-ec2)       MODE="on-ec2"; shift ;;
        --remote)       MODE="remote"; shift ;;
        --dry-run)      DRY_RUN=true; shift ;;
        --sync)         FORCE_SYNC=true; shift ;;
        --no-git-pull)  NO_GIT_PULL=true; shift ;;
        --db)           CLI_DB_NAME="$2"; shift 2 ;;
        --all-dbs)      CLI_DB_NAME="ALL"; shift ;;
        --env)          ENV_FILE="$2"; shift 2 ;;
        -h|--help)      usage; exit 0 ;;
        *)              echo "Opción desconocida: $1" >&2; usage; exit 1 ;;
    esac
done

if [[ -z "${MODE}" ]]; then
    usage
    exit 1
fi

if [[ -f "${ENV_FILE}" ]]; then
    # shellcheck disable=SC1090
    source "${ENV_FILE}"
fi

# Valores configurables (si quedan vacíos en deploy_ec2.env, se autodetectan en EC2)
GIT_BRANCH="${GIT_BRANCH:-main}"
MODULES_LIST="${MODULES_LIST:-jilanquiri_custom autoclient_ruc}"

# Parámetros de conexión AWS (--remote)
EC2_HOST="${EC2_HOST:-}"
EC2_USER="${EC2_USER:-ubuntu}"
EC2_SSH_KEY="${EC2_SSH_KEY:-}"
EC2_CUSTOM_ADDONS_DIR="${EC2_CUSTOM_ADDONS_DIR:-}"

# Parámetros internos de EC2 (--on-ec2) — vacíos = autodetección automática
ODOO_USER="${ODOO_USER:-}"
ODOO_SERVICE="${ODOO_SERVICE:-}"
ODOO_PYTHON="${ODOO_PYTHON:-}"
ODOO_BIN="${ODOO_BIN:-}"
ODOO_CONF="${ODOO_CONF:-}"
DB_NAME="${CLI_DB_NAME:-${DB_NAME:-}}"
DB_USER="${DB_USER:-}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/odoo}"
CONSULTAPERU_API_TOKEN="${CONSULTAPERU_API_TOKEN:-}"

log()  { echo -e "\033[1;34m[DEPLOY]\033[0m $*"; }
ok()   { echo -e "\033[1;32m[OK]\033[0m $*"; }
warn() { echo -e "\033[1;33m[AVISO]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERROR]\033[0m $*" >&2; }

run_cmd() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "[DRY-RUN] $*"
    else
        "$@"
    fi
}

# ==============================================================================
# UTILIDADES DE AUTODETECCIÓN (dentro de EC2)
# ==============================================================================
read_conf_value() {
    local conf_file="$1"
    local key="$2"
    [[ -r "${conf_file}" ]] || return 0
    awk -F'=' -v k="${key}" '
        /^[[:space:]]*[#;]/ { next }
        {
            lhs=$1; gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
            if (lhs == k) {
                sub(/^[^=]*=/, "")
                gsub(/^[[:space:]]+|[[:space:]]+$/, "")
                print
                exit
            }
        }
    ' "${conf_file}"
}

detect_odoo_env_on_ec2() {
    log "Autodetectando entorno de Odoo 19 en esta instancia EC2..."

    # Si alguna ruta vino del .env pero no existe en este servidor, limpiarla para autodetectar
    [[ -n "${ODOO_CONF}"   && ! -f "${ODOO_CONF}" ]]   && ODOO_CONF=""
    [[ -n "${ODOO_BIN}"    && ! -f "${ODOO_BIN}" ]]    && ODOO_BIN=""
    [[ -n "${ODOO_PYTHON}" && ! -x "${ODOO_PYTHON}" ]] && ODOO_PYTHON=""

    # 1. Detectar proceso activo de odoo-bin primero (permite hallar servicio, venv, cwd, conf y addons_path)
    local proc_pid=""
    local proc_cwd=""
    local exec_line=""
    DETECTED_ADDONS_PATH=""
    proc_pid=$(pgrep -f "odoo-bin" | head -n 1 || true)

    if [[ -n "${proc_pid}" ]]; then
        proc_cwd=$(readlink -f "/proc/${proc_pid}/cwd" 2>/dev/null || true)
        if [[ -r "/proc/${proc_pid}/cmdline" ]]; then
            exec_line=$(tr '\0' ' ' < "/proc/${proc_pid}/cmdline")
        fi
        if [[ -z "${ODOO_USER}" ]]; then
            ODOO_USER=$(ps -o user= -p "${proc_pid}" 2>/dev/null | tr -d '[:space:]' || true)
        fi
        # Detectar nombre exacto de servicio systemd desde cgroup (sirve aunque no se llame 'odoo*')
        if [[ -z "${ODOO_SERVICE}" && -r "/proc/${proc_pid}/cgroup" ]]; then
            ODOO_SERVICE=$(sed -n 's|.*/\([^/]*\)\.service$|\1|p' "/proc/${proc_pid}/cgroup" | head -n 1 || true)
        fi
        # Detectar venv activo desde /proc/PID/environ (preserva site-packages del venv)
        if [[ -z "${ODOO_PYTHON}" && -r "/proc/${proc_pid}/environ" ]]; then
            local venv_dir
            venv_dir=$(tr '\0' '\n' < "/proc/${proc_pid}/environ" | awk -F'=' '$1=="VIRTUAL_ENV"{print $2; exit}' || true)
            if [[ -n "${venv_dir}" && -x "${venv_dir}/bin/python3" ]]; then
                ODOO_PYTHON="${venv_dir}/bin/python3"
            fi
        fi
    fi

    # Fallback de servicio systemd buscando unidades 'odoo*'
    if [[ -z "${ODOO_SERVICE}" ]] && command -v systemctl >/dev/null 2>&1; then
        ODOO_SERVICE=$(systemctl list-units --type=service --all --no-legend --no-pager 'odoo*' 2>/dev/null \
            | awk '{print $1}' | sed 's/\.service$//' | head -n 1 || true)
        if [[ -z "${ODOO_SERVICE}" ]]; then
            ODOO_SERVICE=$(systemctl list-unit-files --type=service --no-legend --no-pager 'odoo*' 2>/dev/null \
                | awk '{print $1}' | sed 's/\.service$//' | head -n 1 || true)
        fi
    fi

    if [[ -z "${exec_line}" && -n "${ODOO_SERVICE}" ]] && command -v systemctl >/dev/null 2>&1; then
        exec_line=$(systemctl cat "${ODOO_SERVICE}" 2>/dev/null | awk -F'=' '/^ExecStart=/{sub(/^ExecStart=/,""); print; exit}' || true)
        if [[ -z "${ODOO_USER}" ]]; then
            ODOO_USER=$(systemctl show -p User --value "${ODOO_SERVICE}" 2>/dev/null | tr -d '[:space:]' || true)
        fi
    fi

    # 2. Extraer PYTHON, ODOO_BIN, ODOO_CONF y --addons-path desde exec_line
    if [[ -n "${exec_line}" ]]; then
        local tokens=()
        read -r -a tokens <<< "${exec_line}"
        local i=0
        while [[ $i -lt ${#tokens[@]} ]]; do
            local tok="${tokens[$i]}"
            if [[ -z "${ODOO_PYTHON}" && "${tok}" == *python* ]]; then
                if [[ -x "${tok}" ]]; then
                    ODOO_PYTHON="${tok}"
                elif [[ -n "${proc_cwd}" && -x "${proc_cwd}/${tok}" ]]; then
                    ODOO_PYTHON="${proc_cwd}/${tok}"
                fi
            elif [[ -z "${ODOO_BIN}" && "${tok}" == *odoo-bin ]]; then
                if [[ -f "${tok}" ]]; then
                    ODOO_BIN="${tok}"
                elif [[ -n "${proc_cwd}" && -f "${proc_cwd}/${tok}" ]]; then
                    ODOO_BIN="${proc_cwd}/${tok}"
                fi
            elif [[ "${tok}" == "-c" || "${tok}" == "--config" ]]; then
                if [[ -z "${ODOO_CONF}" && $((i + 1)) -lt ${#tokens[@]} ]]; then
                    local next_tok="${tokens[$((i + 1))]}"
                    if [[ -f "${next_tok}" ]]; then
                        ODOO_CONF="${next_tok}"
                    elif [[ -n "${proc_cwd}" && -f "${proc_cwd}/${next_tok}" ]]; then
                        ODOO_CONF="${proc_cwd}/${next_tok}"
                    fi
                fi
                i=$((i + 1))
            elif [[ -z "${ODOO_CONF}" && "${tok}" == --config=* ]]; then
                local cfg_val="${tok#--config=}"
                if [[ -f "${cfg_val}" ]]; then
                    ODOO_CONF="${cfg_val}"
                elif [[ -n "${proc_cwd}" && -f "${proc_cwd}/${cfg_val}" ]]; then
                    ODOO_CONF="${proc_cwd}/${cfg_val}"
                fi
            elif [[ "${tok}" == "--addons-path" && $((i + 1)) -lt ${#tokens[@]} ]]; then
                DETECTED_ADDONS_PATH="${tokens[$((i + 1))]}"
                i=$((i + 1))
            elif [[ "${tok}" == --addons-path=* ]]; then
                DETECTED_ADDONS_PATH="${tok#--addons-path=}"
            fi
            i=$((i + 1))
        done
    fi

    # 3. Fallbacks amplios si algo quedó vacío
    if [[ -z "${ODOO_BIN}" ]]; then
        for candidate in /opt/odoo/odoo/odoo-bin /opt/odoo19/odoo/odoo-bin /home/ubuntu/odoo19/odoo-bin /usr/bin/odoo "${REPO_DIR}/../odoo/odoo-bin" "${REPO_DIR}/../odoo19/odoo-bin"; do
            if [[ -f "${candidate}" ]]; then
                ODOO_BIN="$(readlink -f "${candidate}")"
                break
            fi
        done
    fi

    local odoo_base_dir=""
    [[ -n "${ODOO_BIN}" ]] && odoo_base_dir="$(dirname "${ODOO_BIN}")"

    local user_home="${HOME}"
    if [[ -n "${ODOO_USER}" ]]; then
        local detected_home
        detected_home=$(getent passwd "${ODOO_USER}" 2>/dev/null | cut -d: -f6 || true)
        [[ -n "${detected_home}" ]] && user_home="${detected_home}"
    fi

    if [[ -z "${ODOO_CONF}" ]]; then
        for candidate in \
            /etc/odoo/odoo.conf \
            /etc/odoo19/odoo.conf \
            /etc/odoo19.conf \
            /etc/odoo-server.conf \
            /etc/odoo.conf \
            /opt/odoo/odoo.conf \
            "${odoo_base_dir}/odoo.conf" \
            "${odoo_base_dir}/odoo19.conf" \
            "${REPO_DIR}/../odoo.conf" \
            "${REPO_DIR}/../odoo19.conf" \
            "${user_home}/odoo.conf" \
            "${user_home}/odoo19.conf" \
            "${user_home}/.odoorc"
        do
            if [[ -n "${candidate}" && -f "${candidate}" ]]; then
                ODOO_CONF="$(readlink -f "${candidate}")"
                break
            fi
        done
    fi

    # Búsqueda final de archivos *odoo*.conf en /etc y en el home del usuario
    if [[ -z "${ODOO_CONF}" ]]; then
        local found_conf
        found_conf=$(find /etc "${REPO_DIR}/.." "${odoo_base_dir:-/tmp}" -maxdepth 2 -type f \( -name "*odoo*.conf" -o -name ".odoorc" \) 2>/dev/null | head -n 1 || true)
        [[ -n "${found_conf}" ]] && ODOO_CONF="$(readlink -f "${found_conf}")"
    fi

    if [[ -z "${ODOO_PYTHON}" ]]; then
        # Priorizar entornos virtuales cercanos (incluyendo *venv* como odoo19-venv) antes que /usr/bin/python3
        local py_candidates=(
            "${user_home}/odoo19-venv/bin/python3"
            "${REPO_DIR}/../odoo19-venv/bin/python3"
            "${odoo_base_dir}/venv/bin/python3"
            "${odoo_base_dir}/../venv/bin/python3"
            "${odoo_base_dir}/entorno_virtual/bin/python3"
            "${odoo_base_dir}/../entorno_virtual/bin/python3"
            "${REPO_DIR}/../venv/bin/python3"
            "${REPO_DIR}/../entorno_virtual/bin/python3"
            /opt/odoo/venv/bin/python3
            /opt/odoo/entorno_virtual/bin/python3
        )
        # Agregar cualquier carpeta *venv* en user_home o junto a odoo19
        for vpy in "${user_home}"/*venv*/bin/python3 "${odoo_base_dir}"/*venv*/bin/python3 "${REPO_DIR}/.."/*venv*/bin/python3; do
            [[ -x "${vpy}" ]] && py_candidates+=("${vpy}")
        done
        py_candidates+=("$(command -v python3 || true)")

        for candidate in "${py_candidates[@]}"; do
            if [[ -n "${candidate}" && -x "${candidate}" ]]; then
                ODOO_PYTHON="${candidate}"
                break
            fi
        done
    fi

    # Construir EFFECTIVE_ADDONS_PATH garantizando que SIEMPRE incluya REPO_DIR (evita 'manifest not found')
    EFFECTIVE_ADDONS_PATH="${DETECTED_ADDONS_PATH}"
    if [[ -z "${EFFECTIVE_ADDONS_PATH}" && -n "${ODOO_CONF}" && -r "${ODOO_CONF}" ]]; then
        local conf_addons
        conf_addons=$(read_conf_value "${ODOO_CONF}" "addons_path")
        if [[ -n "${conf_addons}" && "${conf_addons}" != "False" && "${conf_addons}" != "None" ]]; then
            EFFECTIVE_ADDONS_PATH="${conf_addons}"
        fi
    fi
    if [[ -z "${EFFECTIVE_ADDONS_PATH}" ]]; then
        local base_addons=""
        [[ -n "${odoo_base_dir}" && -d "${odoo_base_dir}/addons" ]] && base_addons="${odoo_base_dir}/addons"
        if [[ -n "${base_addons}" ]]; then
            EFFECTIVE_ADDONS_PATH="${base_addons},${REPO_DIR}"
        else
            EFFECTIVE_ADDONS_PATH="${REPO_DIR}"
        fi
    elif [[ "${EFFECTIVE_ADDONS_PATH}" != *"${REPO_DIR}"* ]]; then
        EFFECTIVE_ADDONS_PATH="${EFFECTIVE_ADDONS_PATH},${REPO_DIR}"
    fi
    EFFECTIVE_ADDONS_PATH=$(echo "${EFFECTIVE_ADDONS_PATH}" | sed 's/[[:space:]]*,[[:space:]]*/,/g')

    if [[ -z "${ODOO_USER}" ]]; then
        if id odoo >/dev/null 2>&1; then
            ODOO_USER="odoo"
        else
            ODOO_USER="$(whoami)"
        fi
    fi

    # 4. Leer db_user y db_name desde odoo.conf
    if [[ -n "${ODOO_CONF}" && -r "${ODOO_CONF}" ]]; then
        if [[ -z "${DB_USER}" ]]; then
            local conf_db_user
            conf_db_user=$(read_conf_value "${ODOO_CONF}" "db_user")
            if [[ -n "${conf_db_user}" && "${conf_db_user}" != "False" && "${conf_db_user}" != "None" ]]; then
                DB_USER="${conf_db_user}"
            fi
        fi
        if [[ -z "${DB_NAME}" ]]; then
            local conf_db_name
            conf_db_name=$(read_conf_value "${ODOO_CONF}" "db_name")
            if [[ -n "${conf_db_name}" && "${conf_db_name}" != "False" && "${conf_db_name}" != "None" ]]; then
                DB_NAME="${conf_db_name}"
            fi
        fi
    fi

    DB_USER="${DB_USER:-${ODOO_USER}}"

    # 5. Autodetectar DB_NAME en PostgreSQL si está vacío o en modo ALL
    TARGET_DBS=()
    if [[ -z "${DB_NAME}" || "${DB_NAME}" == "ALL" ]] && command -v psql >/dev/null 2>&1; then
        local pg_runner="postgres"
        if ! id postgres >/dev/null 2>&1; then
            pg_runner="${DB_USER}"
        fi
        local candidate_dbs
        candidate_dbs=$(sudo -u "${pg_runner}" psql -tAc \
            "SELECT datname FROM pg_database WHERE datistemplate = false AND datname NOT IN ('postgres');" 2>/dev/null || true)

        local odoo_dbs=()
        while IFS= read -r db; do
            [[ -z "${db}" ]] && continue
            local has_ir
            has_ir=$(sudo -u "${pg_runner}" psql -d "${db}" -tAc \
                "SELECT 1 FROM information_schema.tables WHERE table_name = 'ir_module_module' LIMIT 1;" 2>/dev/null || true)
            if [[ "${has_ir}" == "1" ]]; then
                odoo_dbs+=("${db}")
            fi
        done <<< "${candidate_dbs}"

        if [[ "${DB_NAME}" == "ALL" ]]; then
            TARGET_DBS=("${odoo_dbs[@]}")
            DB_NAME=$(IFS=,; echo "${TARGET_DBS[*]}")
        elif [[ ${#odoo_dbs[@]} -eq 1 ]]; then
            TARGET_DBS=("${odoo_dbs[0]}")
            DB_NAME="${odoo_dbs[0]}"
        elif [[ ${#odoo_dbs[@]} -gt 1 ]]; then
            err "Se encontraron varias bases de datos Odoo en PostgreSQL: ${odoo_dbs[*]}"
            err "Elige una opción:"
            err "  - Actualizar solo una : ./scripts/deploy_ec2.sh --remote --db NOMBRE_BD"
            err "  - Actualizar todas    : ./scripts/deploy_ec2.sh --remote --all-dbs"
            err "  - O fija DB_NAME=\"NOMBRE_BD\" (o DB_NAME=\"ALL\") en scripts/deploy_ec2.env"
            exit 1
        fi
    elif [[ -n "${DB_NAME}" ]]; then
        IFS=',' read -r -a TARGET_DBS <<< "${DB_NAME}"
    fi

    # Resumen visible de todo lo detectado
    echo "------------------------------------------------------------"
    echo "  Entorno detectado en EC2:"
    echo "    REPO_DIR     : ${REPO_DIR}"
    echo "    ODOO_SERVICE : ${ODOO_SERVICE:-<no detectado>}"
    echo "    ODOO_USER    : ${ODOO_USER:-<no detectado>}"
    echo "    ODOO_PYTHON  : ${ODOO_PYTHON:-<no detectado>}"
    echo "    ODOO_BIN     : ${ODOO_BIN:-<no detectado>}"
    echo "    ODOO_CONF    : ${ODOO_CONF:-<sin .conf, usando --addons-path>}"
    echo "    ADDONS_PATH  : ${EFFECTIVE_ADDONS_PATH:-<no detectado>}"
    echo "    DB_USER      : ${DB_USER:-<no detectado>}"
    echo "    DB_NAME      : ${DB_NAME:-<no detectado>}"
    echo "    MODULES_LIST : ${MODULES_LIST}"
    echo "------------------------------------------------------------"

    # Validar campos críticos (ODOO_CONF es opcional si se detectó EFFECTIVE_ADDONS_PATH)
    local missing=()
    [[ -z "${ODOO_PYTHON}" ]] && missing+=("ODOO_PYTHON")
    [[ -z "${ODOO_BIN}" ]]    && missing+=("ODOO_BIN")
    [[ -z "${ODOO_CONF}" && -z "${EFFECTIVE_ADDONS_PATH}" ]] && missing+=("ODOO_CONF")
    [[ -z "${DB_NAME}" ]]     && missing+=("DB_NAME")

    if [[ ${#missing[@]} -gt 0 ]]; then
        err "No se pudieron autodetectar los siguientes valores obligatorios: ${missing[*]}"
        err "Defínelos manualmente en scripts/deploy_ec2.env dentro de EC2."
        exit 1
    fi

    # Verificar que REPO_DIR esté en addons_path de odoo.conf
    if [[ -r "${ODOO_CONF}" ]]; then
        local addons_path
        addons_path=$(read_conf_value "${ODOO_CONF}" "addons_path")
        if [[ -n "${addons_path}" && "${addons_path}" != *"${REPO_DIR}"* ]]; then
            warn "La ruta '${REPO_DIR}' no aparece textualmente en addons_path (${addons_path}). Verifica tu odoo.conf."
        fi
    fi
}

run_psql() {
    local target_db="$1"
    shift
    local pg_user="${DB_USER}"
    if ! sudo -u "${pg_user}" psql -d "${target_db}" -tAc "SELECT 1;" >/dev/null 2>&1; then
        pg_user="postgres"
    fi
    sudo -u "${pg_user}" psql -d "${target_db}" "$@"
}

# ==============================================================================
# MODO REMOTO (ejecutado desde tu PC local hacia EC2)
# ==============================================================================
if [[ "${MODE}" == "remote" ]]; then
    if [[ -z "${EC2_HOST}" ]]; then
        err "Define EC2_HOST en ${ENV_FILE} (IP pública de tu instancia en el dashboard de AWS)."
        exit 1
    fi

    SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
    if [[ -n "${EC2_SSH_KEY}" ]]; then
        # Expandir ~ si el usuario escribió ~/.ssh/...
        EC2_SSH_KEY="${EC2_SSH_KEY/#\~/$HOME}"
        if [[ ! -f "${EC2_SSH_KEY}" ]]; then
            err "No se encontró la llave SSH en: ${EC2_SSH_KEY}"
            exit 1
        fi
        chmod 400 "${EC2_SSH_KEY}" 2>/dev/null || true
        SSH_OPTS+=(-i "${EC2_SSH_KEY}")
    fi

    # 1. Verificar o autodetectar EC2_CUSTOM_ADDONS_DIR en el servidor remoto
    if [[ -n "${EC2_CUSTOM_ADDONS_DIR}" ]]; then
        DIR_EXISTS=$(ssh "${SSH_OPTS[@]}" "${EC2_USER}@${EC2_HOST}" \
            "[[ -d '${EC2_CUSTOM_ADDONS_DIR}' ]] && echo yes || echo no")
        if [[ "${DIR_EXISTS}" != "yes" ]]; then
            warn "La ruta '${EC2_CUSTOM_ADDONS_DIR}' no existe en EC2; activando autodetección..."
            EC2_CUSTOM_ADDONS_DIR=""
        fi
    fi

    if [[ -z "${EC2_CUSTOM_ADDONS_DIR}" ]]; then
        log "Conectando a ${EC2_USER}@${EC2_HOST} para autodetectar la carpeta custom_addons..."
        EC2_CUSTOM_ADDONS_DIR=$(ssh "${SSH_OPTS[@]}" "${EC2_USER}@${EC2_HOST}" bash -s <<'DETECT_DIR_EOF'
set -euo pipefail
# A. Buscar en addons_path del odoo.conf activo
CONF=""
PID=$(pgrep -f "odoo-bin" | head -n 1 || true)
if [[ -n "${PID}" && -r "/proc/${PID}/cmdline" ]]; then
    CONF=$(tr '\0' '\n' < "/proc/${PID}/cmdline" | awk '/^(-c|--config)$/{getline; print; exit} /^--config=/{sub(/^--config=/,""); print; exit}')
fi
if [[ -z "${CONF}" ]]; then
    for c in /etc/odoo/odoo.conf /etc/odoo19.conf /etc/odoo.conf /opt/odoo/odoo.conf; do
        [[ -f "$c" ]] && CONF="$c" && break
    done
fi
if [[ -n "${CONF}" && -r "${CONF}" ]]; then
    ADDONS=$(awk -F'=' '/^[[:space:]]*addons_path[[:space:]]*=/{sub(/^[^=]*=/,""); print; exit}' "${CONF}")
    IFS=',' read -r -a PATHS <<< "${ADDONS}"
    for p in "${PATHS[@]}"; do
        p=$(echo "$p" | xargs)
        [[ -z "$p" || ! -d "$p" ]] && continue
        if [[ -d "$p/jilanquiri_custom" || "$p" == *custom* ]]; then
            echo "$p"
            exit 0
        fi
    done
fi
# B. Buscar carpetas con jilanquiri_custom o llamadas custom_addons
FOUND=$(find /opt /home /srv /var/lib/odoo /etc/odoo -maxdepth 4 \( -name "jilanquiri_custom" -o -name "custom_addons" \) -type d 2>/dev/null | head -n 1 || true)
if [[ -n "${FOUND}" ]]; then
    if [[ "$(basename "${FOUND}")" == "jilanquiri_custom" ]]; then
        dirname "${FOUND}"
    else
        echo "${FOUND}"
    fi
fi
DETECT_DIR_EOF
        )
        if [[ -z "${EC2_CUSTOM_ADDONS_DIR}" ]]; then
            err "No se pudo autodetectar la carpeta custom_addons en EC2."
            err "Define EC2_CUSTOM_ADDONS_DIR=\"/ruta/en/ec2/custom_addons\" en ${ENV_FILE}."
            exit 1
        fi
        ok "Carpeta custom_addons detectada en EC2: ${EC2_CUSTOM_ADDONS_DIR}"
    fi

    # 2. Verificar si EC2 tiene repositorio Git en EC2_CUSTOM_ADDONS_DIR
    HAS_REMOTE_GIT=$(ssh "${SSH_OPTS[@]}" "${EC2_USER}@${EC2_HOST}" \
        "[[ -d '${EC2_CUSTOM_ADDONS_DIR}/.git' ]] && echo yes || echo no")

    REMOTE_FLAGS="--on-ec2"
    if [[ "${DRY_RUN}" == "true" ]]; then
        REMOTE_FLAGS+=" --dry-run"
    fi

    if [[ "${FORCE_SYNC}" == "true" || "${HAS_REMOTE_GIT}" != "yes" ]]; then
        if [[ "${HAS_REMOTE_GIT}" != "yes" ]]; then
            warn "${EC2_CUSTOM_ADDONS_DIR} en EC2 no es un repo Git; sincronizando archivos directo por SSH..."
        else
            log "Sincronizando módulos locales directo hacia ${EC2_USER}@${EC2_HOST}:${EC2_CUSTOM_ADDONS_DIR}..."
        fi

        if [[ "${DRY_RUN}" != "true" ]]; then
            if command -v rsync >/dev/null 2>&1; then
                rsync -avz --delete \
                    --exclude='.git' \
                    --exclude='__pycache__' \
                    --exclude='*.pyc' \
                    --exclude='*.env' \
                    --exclude='aws_config.json' \
                    -e "ssh ${SSH_OPTS[*]}" \
                    "${REPO_DIR}/jilanquiri_custom" \
                    "${REPO_DIR}/autoclient_ruc" \
                    "${REPO_DIR}/scripts" \
                    "${EC2_USER}@${EC2_HOST}:${EC2_CUSTOM_ADDONS_DIR}/"
            else
                tar -czf - \
                    --exclude='__pycache__' --exclude='*.pyc' --exclude='*.env' --exclude='aws_config.json' \
                    -C "${REPO_DIR}" jilanquiri_custom autoclient_ruc scripts \
                    | ssh "${SSH_OPTS[@]}" "${EC2_USER}@${EC2_HOST}" "tar -xzf - -C '${EC2_CUSTOM_ADDONS_DIR}'"
            fi
        else
            echo "[DRY-RUN] Sincronizaría jilanquiri_custom, autoclient_ruc y scripts/ hacia ${EC2_CUSTOM_ADDONS_DIR}"
            # Subir solo el script si no existe para poder correr --dry-run en EC2
            ssh "${SSH_OPTS[@]}" "${EC2_USER}@${EC2_HOST}" "mkdir -p '${EC2_CUSTOM_ADDONS_DIR}/scripts'"
            scp "${SSH_OPTS[@]}" "${SCRIPT_DIR}/deploy_ec2.sh" "${EC2_USER}@${EC2_HOST}:${EC2_CUSTOM_ADDONS_DIR}/scripts/deploy_ec2.sh" >/dev/null
        fi
        REMOTE_FLAGS+=" --no-git-pull"
    else
        log "Actualizando repo Git en ${EC2_USER}@${EC2_HOST}:${EC2_CUSTOM_ADDONS_DIR} (rama '${GIT_BRANCH}')..."
        if [[ "${DRY_RUN}" != "true" ]]; then
            ssh "${SSH_OPTS[@]}" "${EC2_USER}@${EC2_HOST}" bash -s -- "${EC2_CUSTOM_ADDONS_DIR}" "${GIT_BRANCH}" <<'GIT_PULL_EOF'
set -euo pipefail
cd "$1"
git fetch origin
git checkout "$2"
git pull --ff-only origin "$2"
GIT_PULL_EOF
        else
            echo "[DRY-RUN] git fetch && git checkout ${GIT_BRANCH} && git pull --ff-only en ${EC2_CUSTOM_ADDONS_DIR}"
            # Asegurar que el script actualizado exista en EC2 para el dry-run
            scp "${SSH_OPTS[@]}" "${SCRIPT_DIR}/deploy_ec2.sh" "${EC2_USER}@${EC2_HOST}:${EC2_CUSTOM_ADDONS_DIR}/scripts/deploy_ec2.sh" >/dev/null
        fi
        REMOTE_FLAGS+=" --no-git-pull"
    fi

    # 3. Ejecutar fase --on-ec2 en el servidor remoto (pasando DB_NAME y token si fueron definidos)
    log "Ejecutando fase de despliegue dentro de EC2..."
    if [[ -n "${DB_NAME}" ]]; then
        if [[ "${DB_NAME}" == "ALL" ]]; then
            REMOTE_FLAGS+=" --all-dbs"
        else
            REMOTE_FLAGS+=" --db ${DB_NAME}"
        fi
    fi
    ssh -t "${SSH_OPTS[@]}" "${EC2_USER}@${EC2_HOST}" \
        "chmod +x '${EC2_CUSTOM_ADDONS_DIR}/scripts/deploy_ec2.sh' && DB_NAME='${DB_NAME}' CONSULTAPERU_API_TOKEN='${CONSULTAPERU_API_TOKEN}' GIT_BRANCH='${GIT_BRANCH}' MODULES_LIST='${MODULES_LIST}' '${EC2_CUSTOM_ADDONS_DIR}/scripts/deploy_ec2.sh' ${REMOTE_FLAGS}"

    ok "Despliegue remoto finalizado."
    exit 0
fi

# ==============================================================================
# MODO EN EC2 (--on-ec2)
# ==============================================================================
detect_odoo_env_on_ec2

# 1. Validación previa de campos manuales x_* en PostgreSQL para cada BD
log "1/6 Verificando tipos de campos x_* existentes en ir_model_fields (${TARGET_DBS[*]})..."
if command -v psql >/dev/null 2>&1; then
    for db in "${TARGET_DBS[@]}"; do
        CONFLICTS=$(run_psql "${db}" -tAc "
            SELECT model || '.' || name || ' (' || ttype || ', state=' || state || ')'
            FROM ir_model_fields
            WHERE (
                (model IN ('crm.lead', 'sale.order') AND name IN ('x_plazo_entrega', 'x_disponibilidad_stock', 'x_marca_sugerida'))
                OR (model = 'sale.order' AND name IN ('x_nro_cuenta_cte', 'x_nro_cci'))
                OR (model = 'sale.order.line' AND name = 'x_marca')
            )
            AND ttype NOT IN ('char', 'text');
        " 2>/dev/null || true)

        if [[ -n "${CONFLICTS}" ]]; then
            err "En BD '${db}' se detectaron campos con tipo incompatible (se esperaba 'char'):"
            echo "${CONFLICTS}" >&2
            err "Abortando despliegue antes de modificar la base de datos."
            exit 1
        fi
    done
    ok "Tipos de campos x_* compatibles (o aún no creados)."
else
    warn "No se encontró 'psql' en el PATH; se omite verificación SQL previa."
fi

# 2. Respaldo de cada base de datos PostgreSQL
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
log "2/6 Generando respaldo de PostgreSQL en ${BACKUP_DIR}..."
run_cmd sudo mkdir -p "${BACKUP_DIR}"
for db in "${TARGET_DBS[@]}"; do
    BACKUP_FILE="${BACKUP_DIR}/${db}_${TIMESTAMP}.dump"
    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "[DRY-RUN] pg_dump -Fc ${db} > ${BACKUP_FILE}"
    else
        PG_DUMP_USER="${DB_USER}"
        if ! sudo -u "${PG_DUMP_USER}" psql -d "${db}" -tAc "SELECT 1;" >/dev/null 2>&1; then
            PG_DUMP_USER="postgres"
        fi
        sudo -u "${PG_DUMP_USER}" pg_dump -Fc "${db}" | sudo tee "${BACKUP_FILE}" >/dev/null
        ok "Respaldo creado correctamente: ${BACKUP_FILE}"
    fi
done

# 3. Actualizar código Git (si aplica) y permisos
log "3/6 Actualizando código y permisos en ${REPO_DIR}..."
if [[ "${NO_GIT_PULL}" != "true" && -d "${REPO_DIR}/.git" ]]; then
    run_cmd git -C "${REPO_DIR}" fetch origin
    run_cmd git -C "${REPO_DIR}" checkout "${GIT_BRANCH}"
    run_cmd git -C "${REPO_DIR}" pull --ff-only origin "${GIT_BRANCH}"
else
    log "   -> Omitiendo git pull (código ya sincronizado)."
fi
if id "${ODOO_USER}" >/dev/null 2>&1; then
    run_cmd sudo chown -R "${ODOO_USER}:${ODOO_USER}" "${REPO_DIR}"
fi

# 4. Detener Odoo una sola vez antes de actualizar las BDs
log "4/6 Deteniendo servicio Odoo..."
if [[ -n "${ODOO_SERVICE}" ]]; then
    run_cmd sudo systemctl stop "${ODOO_SERVICE}"
else
    warn "No se detectó servicio systemd de Odoo; asegúrate de detener Odoo manualmente si sigue corriendo."
fi

# 5. Actualizar/instalar módulos y token opcional en cada BD seleccionada
log "5/6 Aplicando cambios en Odoo para: ${TARGET_DBS[*]}..."
for db in "${TARGET_DBS[@]}"; do
    log "   === Procesando BD: ${db} ==="
    TO_UPDATE=()
    TO_INSTALL=()
    for mod in ${MODULES_LIST}; do
        STATE=""
        if command -v psql >/dev/null 2>&1; then
            STATE=$(run_psql "${db}" -tAc "SELECT state FROM ir_module_module WHERE name = '${mod}' LIMIT 1;" 2>/dev/null || true)
        fi
        if [[ "${STATE}" == "installed" ]]; then
            TO_UPDATE+=("${mod}")
        else
            TO_INSTALL+=("${mod}")
        fi
    done

    # Desactivar vistas antiguas en BD que referencien campos legacy eliminados (evita ParseError al validar nuevas vistas)
    if command -v psql >/dev/null 2>&1; then
        if [[ "${DRY_RUN}" == "true" ]]; then
            echo "[DRY-RUN] Desactivar vistas legacy en ${db} (condicion_pago_requerida/tiempo_entrega_dias/etc.)"
        else
            DEACT=$(run_psql "${db}" -tAc "
                UPDATE ir_ui_view
                SET active = FALSE
                WHERE model IN ('crm.lead', 'sale.order')
                  AND active = TRUE
                  AND (
                      arch_db::text LIKE '%condicion_pago_requerida%'
                      OR arch_db::text LIKE '%tiempo_entrega_dias%'
                      OR arch_db::text LIKE '%requiere_certificado_calidad%'
                      OR arch_db::text LIKE '%contacto_tecnico%'
                  )
                RETURNING id || ':' || name;
            " 2>/dev/null || true)
            if [[ -n "${DEACT}" ]]; then
                log "   -> [${db}] Vistas legacy desactivadas automáticamente: $(echo "${DEACT}" | tr '\n' ' ')"
            fi
        fi
    fi

    ODOO_ARGS=(-d "${db}" --stop-after-init --no-http)
    if [[ -n "${EFFECTIVE_ADDONS_PATH}" ]]; then
        ODOO_ARGS=(--addons-path="${EFFECTIVE_ADDONS_PATH}" "${ODOO_ARGS[@]}")
    fi
    if [[ -n "${ODOO_CONF}" ]]; then
        ODOO_ARGS=(-c "${ODOO_CONF}" "${ODOO_ARGS[@]}")
    fi
    if [[ ${#TO_UPDATE[@]} -gt 0 ]]; then
        JOINED_U=$(IFS=,; echo "${TO_UPDATE[*]}")
        ODOO_ARGS+=(-u "${JOINED_U}")
        log "   -> [${db}] Actualizar (-u): ${JOINED_U}"
    fi
    if [[ ${#TO_INSTALL[@]} -gt 0 ]]; then
        JOINED_I=$(IFS=,; echo "${TO_INSTALL[*]}")
        ODOO_ARGS+=(-i "${JOINED_I}")
        log "   -> [${db}] Instalar (-i):   ${JOINED_I}"
    fi

    if [[ "$(whoami)" == "${ODOO_USER}" ]]; then
        run_cmd "${ODOO_PYTHON}" "${ODOO_BIN}" "${ODOO_ARGS[@]}"
    else
        run_cmd sudo -u "${ODOO_USER}" "${ODOO_PYTHON}" "${ODOO_BIN}" "${ODOO_ARGS[@]}"
    fi

    if [[ -n "${CONSULTAPERU_API_TOKEN}" ]] && command -v psql >/dev/null 2>&1; then
        log "   -> [${db}] Guardando parámetro autoclient_ruc.api_token en ir_config_parameter..."
        if [[ "${DRY_RUN}" == "true" ]]; then
            echo "[DRY-RUN] UPSERT ir_config_parameter (autoclient_ruc.api_token) en ${db}"
        else
            # Nota: psql solo interpola :'token' leyendo desde stdin (no con -c)
            run_psql "${db}" -v ON_ERROR_STOP=1 -v token="${CONSULTAPERU_API_TOKEN}" <<'SQL_EOF' >/dev/null
INSERT INTO ir_config_parameter (key, value, create_uid, create_date, write_uid, write_date)
VALUES ('autoclient_ruc.api_token', :'token', 1, NOW(), 1, NOW())
ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, write_date = NOW();
SQL_EOF
            ok "[${db}] Token autoclient_ruc.api_token guardado correctamente."
        fi
    elif command -v psql >/dev/null 2>&1; then
        EXISTING_TOKEN=$(run_psql "${db}" -tAc "SELECT value FROM ir_config_parameter WHERE key = 'autoclient_ruc.api_token' LIMIT 1;" 2>/dev/null || true)
        if [[ -z "${EXISTING_TOKEN}" ]]; then
            warn "[${db}] autoclient_ruc.api_token NO está configurado en esta BD."
            warn "         Para activar el autocompletado de RUC, configúralo en Odoo -> Ajustes -> Consulta Perú"
            warn "         o define CONSULTAPERU_API_TOKEN en scripts/deploy_ec2.env y vuelve a ejecutar."
        else
            ok "[${db}] autoclient_ruc.api_token ya está configurado en la BD."
        fi
    fi
done

# 6. Reiniciar servicio Odoo
log "6/6 Iniciando servicio Odoo..."
if [[ -n "${ODOO_SERVICE}" ]]; then
    run_cmd sudo systemctl start "${ODOO_SERVICE}"
    if [[ "${DRY_RUN}" != "true" ]]; then
        sleep 2
        if sudo systemctl is-active --quiet "${ODOO_SERVICE}"; then
            ok "Servicio '${ODOO_SERVICE}' activo y funcionando."
        else
            err "El servicio '${ODOO_SERVICE}' no quedó activo. Revisa logs con: sudo journalctl -u ${ODOO_SERVICE} -n 80"
            exit 1
        fi
    fi
fi

ok "Despliegue completado con éxito."
