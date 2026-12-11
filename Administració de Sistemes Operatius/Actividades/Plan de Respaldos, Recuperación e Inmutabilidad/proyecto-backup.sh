#!/usr/bin/env bash
# =============================================================================
# proyecto-backup.sh — Backup cifrado y deduplicado (Estrategia 3-2-1) de srv-web
#
# Flujo:
#   1. Comprobaciones previas (root, restic, permisos de la clave, repo local)
#   2. Volcado consistente de MariaDB (texto plano, sin comprimir)
#   3. restic backup  -> repositorio LOCAL   (soporte 1: disco local)
#   4. Retención + check del repositorio local
#   5. restic copy    -> repositorio NAS     (soporte 2: red, SFTP)
#   6. restic copy    -> repositorio OFFSITE (disco desconectable, si está montado)
#
# Ubicación recomendada: /usr/local/sbin/proyecto-backup.sh (root:root, 700)
# =============================================================================

# -E : hace que el trap ERR también se herede dentro de funciones
# -e : aborta si un comando falla        -u : error si se usa una variable sin definir
# -o pipefail : una tubería falla si falla CUALQUIER comando de ella
set -Eeuo pipefail

# Cron/systemd arrancan con un PATH mínimo: lo fijamos de forma explícita
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# ------------------------------- CONFIGURACIÓN -------------------------------
# La passphrase NUNCA va en el script: restic la lee de este archivo (chmod 600)
RESTIC_PASSWORD_FILE="/etc/restic.key"
export RESTIC_PASSWORD_FILE

REPO_LOCAL="/var/backups/restic-local"
REPO_NAS="sftp:nas:/srv/backups/restic-web"
OFFSITE_MOUNT="/mnt/offsite"
REPO_OFFSITE="${OFFSITE_MOUNT}/restic-offsite"

DB_NAME="tienda"
DUMP_DIR="/var/backups/db"

# Qué se respalda (la clave de restic se excluye más abajo)
BACKUP_PATHS=(/etc /var/www/html "${DUMP_DIR}")

# Política de retención
KEEP_DAILY=7
KEEP_WEEKLY=4
KEEP_MONTHLY=6

LOCK_FILE="/run/proyecto-backup.lock"
FAILED=0   # pasa a 1 si falla alguna réplica (NAS / offsite)

# --------------------------------- FUNCIONES ---------------------------------
log() {
    # Uso: log NIVEL "mensaje"  -> sale por stdout y systemd lo guarda en el journal
    printf '%s [%s] %s\n' "$(date '+%F %T')" "$1" "$2"
}

# Si algo aborta el script, dejamos constancia de en qué línea y comando
trap 'log ERROR "Abortado en la línea ${LINENO}: ${BASH_COMMAND}"' ERR

preflight() {
    [[ $EUID -eq 0 ]] || { log ERROR "Debe ejecutarse como root"; exit 1; }
    command -v restic >/dev/null || { log ERROR "restic no está instalado"; exit 1; }
    [[ -f "$RESTIC_PASSWORD_FILE" ]] || { log ERROR "Falta ${RESTIC_PASSWORD_FILE}"; exit 1; }
    [[ "$(stat -c '%a' "$RESTIC_PASSWORD_FILE")" == "600" ]] \
        || { log ERROR "${RESTIC_PASSWORD_FILE} debe tener permisos 600"; exit 1; }
    [[ -d "$REPO_LOCAL" ]] || { log ERROR "No existe el repo local ${REPO_LOCAL}"; exit 1; }
}

dump_db() {
    log INFO "Volcando MariaDB (${DB_NAME})"
    install -d -m 700 "$DUMP_DIR"
    local tmp="${DUMP_DIR}/${DB_NAME}.sql.tmp"
    # --single-transaction: snapshot consistente sin bloquear las tablas InnoDB
    mariadb-dump --single-transaction --routines --events --databases "$DB_NAME" > "$tmp"
    # Solo si el volcado salió bien y no está vacío sustituimos el anterior
    [[ -s "$tmp" ]] || { log ERROR "El volcado está vacío"; exit 1; }
    mv -f "$tmp" "${DUMP_DIR}/${DB_NAME}.sql"
}

prune_repo() {
    restic -r "$1" forget \
        --keep-daily "$KEEP_DAILY" --keep-weekly "$KEEP_WEEKLY" --keep-monthly "$KEEP_MONTHLY" \
        --prune
}

sync_repo() {
    # Replica los snapshots del repo local a otro repo y aplica la retención allí.
    # "|| return 1" para que el fallo de una réplica no mate las demás.
    local repo="$1"
    restic -r "$repo" copy --from-repo "$REPO_LOCAL" --from-password-file "$RESTIC_PASSWORD_FILE" || return 1
    prune_repo "$repo" || return 1
}

# ----------------------------------- MAIN ------------------------------------
main() {
    # Evita dos ejecuciones simultáneas (p. ej. timer + ejecución manual)
    exec 9>"$LOCK_FILE"
    flock -n 9 || { log ERROR "Ya hay un backup en curso"; exit 1; }

    log INFO "=== Inicio del backup ==="
    preflight
    dump_db

    log INFO "Backup -> repositorio LOCAL"
    restic -r "$REPO_LOCAL" backup "${BACKUP_PATHS[@]}" \
        --exclude /etc/restic.key --tag proyecto

    log INFO "Retención y verificación del repositorio LOCAL"
    prune_repo "$REPO_LOCAL"
    restic -r "$REPO_LOCAL" check

    log INFO "Replicando -> NAS"
    sync_repo "$REPO_NAS" || { log ERROR "Falló la réplica al NAS"; FAILED=1; }

    if mountpoint -q "$OFFSITE_MOUNT" && [[ -d "$REPO_OFFSITE" ]]; then
        log INFO "Replicando -> OFFSITE"
        sync_repo "$REPO_OFFSITE" || { log ERROR "Falló la réplica offsite"; FAILED=1; }
    else
        log WARN "Disco offsite no conectado: se omite la 3ª copia"
    fi

    log INFO "=== Fin del backup (estado: ${FAILED}) ==="
    exit "$FAILED"
}

main "$@"
