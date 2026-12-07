#!/usr/bin/env bash
# ==============================================================================
# Script de despliegue seguro para Odoo 19 (Jilanquiri SAC) en AWS EC2
# Modos:
#   ./scripts/deploy_ec2.sh --on-ec2   -> Ejecuta respaldo, validación, pull y
#                                         actualización/instalación de módulos en EC2.
#   ./scripts/deploy_ec2.sh --remote   -> Desde tu PC local: conecta por SSH a EC2,
#                                         actualiza el repo y ejecuta --on-ec2.
#   Opciones: --dry-run (muestra los comandos sin ejecutar cambios destructivos)
#             --env /ruta/deploy_ec2.env (archivo de variables personalizado)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${SCRIPT_DIR}/deploy_ec2.env"

MODE=""
DRY_RUN=false

usage() {
    cat <<EOF
Uso: $0 (--on-ec2 | --remote) [--dry-run] [--env RUTA_ENV]

Ejemplos:
  # En el servidor AWS EC2:
  $0 --on-ec2
  $0 --on-ec2 --dry-run

  # Desde tu máquina local hacia AWS EC2:
  $0 --remote

Copia scripts/deploy_ec2.env.example a scripts/deploy_ec2.env y ajusta tus rutas.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --on-ec2)   MODE="on-ec2"; shift ;;
        --remote)   MODE="remote"; shift ;;
        --dry-run)  DRY_RUN=true; shift ;;
        --env)      ENV_FILE="$2"; shift 2 ;;
        -h|--help)  usage; exit 0 ;;
        *)          echo "Opción desconocida: $1" >&2; usage; exit 1 ;;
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

# Valores por defecto (pueden sobrescribirse en deploy_ec2.env o variables de entorno)
GIT_BRANCH="${GIT_BRANCH:-main}"
MODULES_LIST="${MODULES_LIST:-jilanquiri_custom autoclient_ruc}"

# Parámetros locales -> EC2 (--remote)
EC2_HOST="${EC2_HOST:-}"
EC2_USER="${EC2_USER:-ubuntu}"
EC2_SSH_KEY="${EC2_SSH_KEY:-}"
EC2_CUSTOM_ADDONS_DIR="${EC2_CUSTOM_ADDONS_DIR:-/opt/odoo/custom_addons}"

# Parámetros en EC2 (--on-ec2)
ODOO_USER="${ODOO_USER:-odoo}"
ODOO_SERVICE="${ODOO_SERVICE:-odoo}"
ODOO_PYTHON="${ODOO_PYTHON:-/opt/odoo/venv/bin/python3}"
ODOO_BIN="${ODOO_BIN:-/opt/odoo/odoo/odoo-bin}"
ODOO_CONF="${ODOO_CONF:-/etc/odoo/odoo.conf}"
DB_NAME="${DB_NAME:-odoo19}"
DB_USER="${DB_USER:-odoo}"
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
# MODO REMOTO (ejecutado desde tu PC local hacia EC2)
# ==============================================================================
if [[ "${MODE}" == "remote" ]]; then
    if [[ -z "${EC2_HOST}" ]]; then
        err "Define EC2_HOST en ${ENV_FILE} o como variable de entorno."
        exit 1
    fi

    SSH_OPTS=(-o StrictHostKeyChecking=accept-new)
    if [[ -n "${EC2_SSH_KEY}" ]]; then
        SSH_OPTS+=(-i "${EC2_SSH_KEY}")
    fi

    REMOTE_FLAGS="--on-ec2"
    if [[ "${DRY_RUN}" == "true" ]]; then
        REMOTE_FLAGS+=" --dry-run"
    fi

    log "Conectando a ${EC2_USER}@${EC2_HOST} para desplegar rama '${GIT_BRANCH}'..."
    ssh "${SSH_OPTS[@]}" "${EC2_USER}@${EC2_HOST}" bash -s -- "${EC2_CUSTOM_ADDONS_DIR}" "${GIT_BRANCH}" "${REMOTE_FLAGS}" <<'REMOTE_EOF'
set -euo pipefail
ADDONS_DIR="$1"
BRANCH="$2"
FLAGS="$3"

cd "${ADDONS_DIR}"
git fetch origin
git checkout "${BRANCH}"
git pull --ff-only origin "${BRANCH}"
chmod +x scripts/deploy_ec2.sh
./scripts/deploy_ec2.sh ${FLAGS}
REMOTE_EOF
    ok "Despliegue remoto finalizado."
    exit 0
fi

# ==============================================================================
# MODO EN EC2 (--on-ec2)
# ==============================================================================
log "Iniciando despliegue en EC2 (rama: ${GIT_BRANCH}, BD: ${DB_NAME})"

# 1. Validación previa de campos manuales x_* en PostgreSQL (evita fallos de tipo)
log "1/6 Verificando tipos de campos x_* existentes en ir_model_fields..."
if command -v psql >/dev/null 2>&1; then
    CONFLICTS=$(sudo -u "${DB_USER}" psql -d "${DB_NAME}" -tAc "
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
        err "Se detectaron campos existentes con tipo incompatible (se esperaba 'char'):"
        echo "${CONFLICTS}" >&2
        err "Abortando despliegue antes de modificar la base de datos."
        exit 1
    fi
    ok "Tipos de campos x_* compatibles (o aún no creados)."
else
    warn "No se encontró 'psql' en el PATH; se omite verificación SQL previa."
fi

# 2. Respaldo de la base de datos PostgreSQL
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_FILE="${BACKUP_DIR}/${DB_NAME}_${TIMESTAMP}.dump"
log "2/6 Generando respaldo de PostgreSQL en ${BACKUP_FILE}..."
run_cmd sudo mkdir -p "${BACKUP_DIR}"
if [[ "${DRY_RUN}" == "true" ]]; then
    echo "[DRY-RUN] sudo -u ${DB_USER} pg_dump -Fc ${DB_NAME} > ${BACKUP_FILE}"
else
    sudo -u "${DB_USER}" pg_dump -Fc "${DB_NAME}" | sudo tee "${BACKUP_FILE}" >/dev/null
    ok "Respaldo creado correctamente: ${BACKUP_FILE}"
fi

# 3. Actualizar código Git y permisos
log "3/6 Actualizando repositorio en ${REPO_DIR} (rama ${GIT_BRANCH})..."
run_cmd git -C "${REPO_DIR}" fetch origin
run_cmd git -C "${REPO_DIR}" checkout "${GIT_BRANCH}"
run_cmd git -C "${REPO_DIR}" pull --ff-only origin "${GIT_BRANCH}"
if id "${ODOO_USER}" >/dev/null 2>&1; then
    run_cmd sudo chown -R "${ODOO_USER}:${ODOO_USER}" "${REPO_DIR}"
fi

# 4. Detectar qué módulos actualizar (-u) y cuáles instalar (-i)
log "4/6 Detectando estado actual de los módulos (${MODULES_LIST})..."
TO_UPDATE=()
TO_INSTALL=()
for mod in ${MODULES_LIST}; do
    STATE=""
    if command -v psql >/dev/null 2>&1; then
        STATE=$(sudo -u "${DB_USER}" psql -d "${DB_NAME}" -tAc \
            "SELECT state FROM ir_module_module WHERE name = '${mod}' LIMIT 1;" 2>/dev/null || true)
    fi
    if [[ "${STATE}" == "installed" ]]; then
        TO_UPDATE+=("${mod}")
    else
        TO_INSTALL+=("${mod}")
    fi
done

ODOO_ARGS=(-c "${ODOO_CONF}" -d "${DB_NAME}" --stop-after-init)
if [[ ${#TO_UPDATE[@]} -gt 0 ]]; then
    JOINED_U=$(IFS=,; echo "${TO_UPDATE[*]}")
    ODOO_ARGS+=(-u "${JOINED_U}")
    log "   -> Módulos a actualizar (-u): ${JOINED_U}"
fi
if [[ ${#TO_INSTALL[@]} -gt 0 ]]; then
    JOINED_I=$(IFS=,; echo "${TO_INSTALL[*]}")
    ODOO_ARGS+=(-i "${JOINED_I}")
    log "   -> Módulos a instalar (-i):   ${JOINED_I}"
fi

# 5. Detener Odoo, aplicar actualización/instalación y reiniciar
log "5/6 Deteniendo servicio '${ODOO_SERVICE}' y aplicando cambios en Odoo..."
run_cmd sudo systemctl stop "${ODOO_SERVICE}"
run_cmd sudo -u "${ODOO_USER}" "${ODOO_PYTHON}" "${ODOO_BIN}" "${ODOO_ARGS[@]}"

# Opcional: configurar token de Consulta Perú en BD sin almacenarlo en Git
if [[ -n "${CONSULTAPERU_API_TOKEN}" ]] && command -v psql >/dev/null 2>&1; then
    log "   -> Guardando parámetro autoclient_ruc.api_token en ir_config_parameter..."
    if [[ "${DRY_RUN}" == "true" ]]; then
        echo "[DRY-RUN] UPSERT ir_config_parameter (autoclient_ruc.api_token)"
    else
        sudo -u "${DB_USER}" psql -d "${DB_NAME}" -v token="${CONSULTAPERU_API_TOKEN}" -c "
            INSERT INTO ir_config_parameter (key, value, create_uid, create_date, write_uid, write_date)
            VALUES ('autoclient_ruc.api_token', :'token', 1, NOW(), 1, NOW())
            ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, write_date = NOW();
        " >/dev/null
    fi
fi

log "6/6 Iniciando servicio '${ODOO_SERVICE}'..."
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

ok "Despliegue completado con éxito."
