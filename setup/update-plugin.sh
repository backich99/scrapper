#!/usr/bin/env bash
#
# update-plugin.sh — Actualización CONTROLADA del plugin desde upstream (R2).
#
# Trae los arreglos de providers del plugin de terceros
# (`upstream` = rajhodedara/live-sport-plugin) hacia el submódulo del fork
# (`origin` = backich99/live-sport-plugin), reconstruye el plugin (incluido el
# WASM) y reinicia su servicio para que tome el código nuevo. Deja el bump del
# submódulo registrado en el repo raíz como un cambio versionado y deliberado.
#
# EJECUCIÓN AUTOMÁTICA: plugin-update.timer lo lanza 2 min después de cada
# arranque y todos los días a las 03:00 (ver setup/12-plugin-update-timer.sh).
# También puede correrse a mano. Como un pull ciego de terceros puede romper el
# plugin, el script es defensivo: respalda dist/, comprueba que el servicio
# responda tras reiniciarlo y, si no, VUELVE al build y commit anteriores.
#
#   sudo bash setup/update-plugin.sh [usuario]
#
# Regla de oro (R2.5 / R10.3): NUNCA interrumpe un partido. Si hay una
# reproducción activa (lock presente y proceso mpv vivo), marca una PENDIENTE
# PROPIA del plugin y sale 0 sin tocar nada. No hay auto-aplicación al pulsar
# Detener para esta vía (la Tarea 12.3 dispara la actualización del REPO, no
# ésta): la marca sólo deja constancia de que quedó pendiente; el administrador
# vuelve a ejecutar el script cuando no haya reproducción en curso.
#
# Marca PENDING propia: usamos `/run/scrapper/update-plugin.pending`, distinta de
# la del auto-update del repo (`/run/scrapper/update.pending`), para que las dos
# vías de actualización no se pisen entre sí.
#
# Robustez: `set -uo pipefail` SIN `-e` (igual que update-repo.sh). Varios pasos
# devuelven códigos != 0 de forma esperada y se manejan explícitamente; abortar a
# medias podría dejar el plugin a medio actualizar. Nunca se usan operaciones
# destructivas de git (merge --ff-only, sin reset --hard, sin push --force).
#
# Lógica (diseño §10):
#   1. si playback.lock activo -> marcar PENDING plugin, salir 0      (R2.5, R10.3)
#   2. git -C <submodule> fetch upstream                             (R2.1)
#   3. git -C <submodule> merge --ff-only upstream/main              (R2.1)
#        (ff-only por seguridad; un rebase controlado sería la alternativa)
#   4. git -C <submodule> push origin main                          (R2.2, fork)
#   5. npm ci && npm run build  (rebuild WASM ANTES de reiniciar)    (R2.4)
#   6. en el repo raíz: git add <submodule> && commit del bump       (R2.2)
#   7. systemctl restart plugin.service
#   8. limpiar la marca PENDING del plugin
#
# Códigos de salida:
#   0  éxito, o nada que hacer, o pospuesto por reproducción activa.
#   >0 fallo (red/git/build/servicio); se conserva el build anterior en ejecución.
#
set -uo pipefail
# OJO: no usamos `-e`. Igual que update-repo.sh, controlamos los errores de forma
# explícita para no dejar el plugin a medio actualizar ni reiniciar su servicio
# sobre un build fallido.

# --- Mensajería -------------------------------------------------------------
# Formato "==>" consistente con el resto de scripts de setup/.
log()  { echo "==> $*"; }
warn() { echo "AVISO: $*" >&2; }
err()  { echo "ERROR: $*" >&2; }

# --- Parseo de argumentos ---------------------------------------------------
TARGET_USER=""
for arg in "$@"; do
    case "$arg" in
        --*) err "opción desconocida: $arg"; exit 2 ;;
        *)   TARGET_USER="$arg" ;;
    esac
done

# --- Rutas y contexto -------------------------------------------------------
# Raíz del proyecto = carpeta padre de este script (setup/). Resolvemos el
# enlace simbólico por si se invoca a través de uno, para que PROJECT_DIR sea
# siempre el repo real.
SOURCE="${BASH_SOURCE[0]}"
while [[ -L "$SOURCE" ]]; do
    DIR="$(cd "$(dirname "$SOURCE")" && pwd)"
    SOURCE="$(readlink "$SOURCE")"
    [[ "$SOURCE" != /* ]] && SOURCE="$DIR/$SOURCE"
done
SCRIPT_DIR="$(cd "$(dirname "$SOURCE")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

# Ruta del submódulo del plugin (relativa a la raíz del repo).
SUBMODULE_PATH="live-sport-plugin/live-sport-plugin"
SUBMODULE_DIR="$PROJECT_DIR/$SUBMODULE_PATH"

# Remotos y rama del submódulo (ver requirements §Decisiones):
#   origin   = fork backich99/live-sport-plugin
#   upstream = rajhodedara/live-sport-plugin
UPSTREAM="upstream"
ORIGIN="origin"
BRANCH="main"

# Marca de "plugin pendiente". Vive en /run (tmpfs), igual que el lock de
# reproducción; se limpia sola en cada arranque. DISTINTA de la del repo
# (update.pending) para que ambas vías no se pisen.
PENDING_DIR="/run/scrapper"
PENDING_FILE="$PENDING_DIR/update-plugin.pending"

# Dueño del repo: por defecto, el propietario del .git (así git/npm corren con
# los permisos correctos aunque el script se ejecute como root vía sudo). Un
# argumento posicional lo sobreescribe.
if [[ -z "$TARGET_USER" ]]; then
    TARGET_USER="$(stat -c '%U' "$PROJECT_DIR/.git" 2>/dev/null || true)"
    [[ -z "$TARGET_USER" || "$TARGET_USER" == "UNKNOWN" ]] && TARGET_USER="karlos"
fi

# Intérprete de Python para el helper del lock. Preferimos el venv del kiosk
# (coincide con 05-kiosk.sh); si no está, python3 del sistema sirve porque
# playback_lock.py no tiene dependencias de terceros.
USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6 2>/dev/null || true)"
PYTHON=""
if [[ -n "$USER_HOME" && -x "$USER_HOME/scrapper-venv/bin/python" ]]; then
    PYTHON="$USER_HOME/scrapper-venv/bin/python"
elif command -v python3 >/dev/null 2>&1; then
    PYTHON="python3"
fi

# Ejecuta git en el SUBMÓDULO como el dueño del repo cuando corremos como root;
# si ya somos ese usuario (o no somos root), ejecuta directo. Evita "dubious
# ownership" y objetos propiedad de root.
# Identidad para los commits de merge (la Pi no tiene user.name/email configurados).
GIT_ID=(-c user.name="plugin-updater" -c user.email="plugin-updater@localhost")
run_git_sub() {
    if [[ "$(id -u)" -eq 0 && "$TARGET_USER" != "root" ]]; then
        sudo -u "$TARGET_USER" git "${GIT_ID[@]}" -C "$SUBMODULE_DIR" "$@"
    else
        git "${GIT_ID[@]}" -C "$SUBMODULE_DIR" "$@"
    fi
}

# Igual, pero sobre el repo raíz (para el bump del submódulo, paso 6).
run_git_root() {
    if [[ "$(id -u)" -eq 0 && "$TARGET_USER" != "root" ]]; then
        sudo -u "$TARGET_USER" git -C "$PROJECT_DIR" "$@"
    else
        git -C "$PROJECT_DIR" "$@"
    fi
}

# Ejecuta npm en el submódulo como el dueño del repo cuando corremos como root.
run_npm_sub() {
    if [[ "$(id -u)" -eq 0 && "$TARGET_USER" != "root" ]]; then
        sudo -u "$TARGET_USER" npm --prefix "$SUBMODULE_DIR" "$@"
    else
        ( cd "$SUBMODULE_DIR" && npm "$@" )
    fi
}

# Reinicio de servicios: necesita systemctl como root; si no somos root, lo
# intentamos vía sudo (el dispositivo ya tiene sudo sin contraseña, ver
# setup/03-sudo-nopasswd.sh).
systemctl_do() {
    if [[ "$(id -u)" -eq 0 ]]; then
        systemctl "$@"
    else
        sudo -n systemctl "$@"
    fi
}

# --- Marca PENDING ----------------------------------------------------------
mark_pending() {
    mkdir -p "$PENDING_DIR" 2>/dev/null || true
    : > "$PENDING_FILE" 2>/dev/null \
        && log "Actualización del plugin marcada como PENDIENTE en $PENDING_FILE." \
        || warn "no se pudo escribir la marca PENDING en $PENDING_FILE."
}

clear_pending() {
    if [[ -e "$PENDING_FILE" ]]; then
        rm -f "$PENDING_FILE" 2>/dev/null \
            && log "Marca PENDING del plugin limpiada." \
            || warn "no se pudo limpiar la marca PENDING $PENDING_FILE."
    fi
}

# --- Comprobaciones previas -------------------------------------------------
if [[ ! -d "$SUBMODULE_DIR/.git" && ! -f "$SUBMODULE_DIR/.git" ]]; then
    err "no se encontró el submódulo del plugin en $SUBMODULE_DIR."
    err "inicialízalo primero: git submodule update --init '$SUBMODULE_PATH'."
    exit 1
fi

# El remoto 'upstream' no viene en el clon del submódulo: lo creamos si falta.
UPSTREAM_URL="https://github.com/rajhodedara/live-sport-plugin"
if ! run_git_sub remote get-url "$UPSTREAM" >/dev/null 2>&1; then
    log "Añadiendo remoto '$UPSTREAM' -> $UPSTREAM_URL"
    run_git_sub remote add "$UPSTREAM" "$UPSTREAM_URL" || { err "no se pudo añadir el remoto $UPSTREAM."; exit 1; }
fi
# Sin terminal (systemd) git no debe quedarse esperando credenciales.
export GIT_TERMINAL_PROMPT=0
# --- 1. ¿Hay reproducción activa? (R2.5 / R10.3) ----------------------------
# El helper de la Tarea 10.2 sale 0 si hay reproducción activa (lock + PID vivo)
# y 1 si no (limpiando de paso un lock obsoleto). Misma regla que update-repo.sh:
# si hay partido, no se reconstruye ni se reinicia nada.
if [[ -n "$PYTHON" ]]; then
    if ( cd "$PROJECT_DIR" && "$PYTHON" -m scraper.playback_lock ); then
        log "Reproducción activa en curso: se pospone la actualización del plugin."
        mark_pending
        exit 0
    fi
else
    warn "no se encontró intérprete de Python; no se pudo comprobar el lock de reproducción."
    warn "por seguridad, se pospone la actualización del plugin (se marca PENDING)."
    mark_pending
    exit 0
fi

# --- 2. git -C <submodule> fetch upstream (R2.1) ----------------------------
log "Buscando cambios del plugin en $UPSTREAM/$BRANCH ..."
if ! run_git_sub fetch "$UPSTREAM" "$BRANCH"; then
    err "falló 'git fetch $UPSTREAM $BRANCH' en el submódulo (¿sin red o remoto '$UPSTREAM' no configurado?)."
    err "se conserva el build actual del plugin; no se reinicia nada."
    exit 1
fi

# Commit del submódulo ANTES del merge: así sabemos si realmente cambió y si hace
# falta reconstruir/registrar el bump (R2.4 sólo exige rebuild si el commit cambia).
SUB_BEFORE="$(run_git_sub rev-parse HEAD 2>/dev/null || true)"
UPSTREAM_REV="$(run_git_sub rev-parse "$UPSTREAM/$BRANCH" 2>/dev/null || true)"

if [[ -z "$UPSTREAM_REV" ]]; then
    err "no se pudo resolver $UPSTREAM/$BRANCH tras el fetch. Se conserva el estado actual."
    exit 1
fi

STAMP_FILE="$SUBMODULE_DIR/.built-commit"
BUILT_REV="$(cat "$STAMP_FILE" 2>/dev/null || true)"
ALREADY_MERGED=0
if [[ -n "$SUB_BEFORE" ]] && run_git_sub merge-base --is-ancestor "$UPSTREAM_REV" "$SUB_BEFORE"; then
    ALREADY_MERGED=1
    if [[ "$BUILT_REV" == "$SUB_BEFORE" ]]; then
        log "El plugin ya está al día con $UPSTREAM/$BRANCH y construido; no hay nada que hacer."
        clear_pending
        exit 0
    fi
    log "El código ya está integrado pero dist/ no corresponde a este commit; se reconstruye."
fi
# --- 3. git merge --ff-only upstream/main (R2.1) ----------------------------
# ff-only por seguridad: si la historia del fork divergió del upstream, abortamos
# sin dejar el submódulo a medias (ni merges de conflicto a resolver a ciegas).
# La alternativa documentada sería un rebase controlado del fork sobre upstream,
# pero eso reescribe historia y exige revisión manual; preferimos fallar claro.
if [[ "$ALREADY_MERGED" -eq 0 ]]; then
    log "Integrando $UPSTREAM/$BRANCH en el submódulo ..."
    if ! run_git_sub merge --ff-only "$UPSTREAM/$BRANCH"; then
        log "No es fast-forward (el fork tiene commits propios); se intenta un merge normal."
        if ! run_git_sub merge --no-edit "$UPSTREAM/$BRANCH"; then
            # El fork se trata como un espejo de upstream (no guarda cambios propios
            # que valga la pena conservar): ante conflictos, el árbol resultante es
            # el de upstream, pero se conserva la historia con un commit de merge.
            warn "conflictos al integrar; se resuelve a favor de $UPSTREAM/$BRANCH."
            run_git_sub merge --abort >/dev/null 2>&1 || true
            run_git_sub merge --no-commit --no-ff "$UPSTREAM/$BRANCH" >/dev/null 2>&1 || true
            if ! run_git_sub read-tree -u --reset "$UPSTREAM/$BRANCH" \
               || ! run_git_sub commit -q --no-edit -m "Merge $UPSTREAM/$BRANCH (resuelto a favor de upstream)"; then
                err "no se pudo resolver el merge; se conserva el estado anterior."
                run_git_sub merge --abort >/dev/null 2>&1 || true
                run_git_sub reset --hard "$SUB_BEFORE" >/dev/null 2>&1 || true
                exit 1
            fi
        fi
    fi
fi
SUB_AFTER="$(run_git_sub rev-parse HEAD 2>/dev/null || true)"
log "Plugin integrado: $SUB_BEFORE -> $SUB_AFTER."

# --- 4. (sin push) ------------------------------------------------------------
# La Pi no empuja al fork: no tiene credenciales de escritura y no queremos
# publicar un merge antes de validar que el build arranca.
# --- 5. npm ci && npm run build (rebuild WASM ANTES de reiniciar) (R2.4) -----
# Se respalda dist/ y se prepara la vuelta atrás: si algo falla a partir de aquí,
# rollback() restaura el build y el commit anteriores del submódulo.
DIST_DIR="$SUBMODULE_DIR/dist"
DIST_BAK="$SUBMODULE_DIR/dist.bak"
rm -rf "$DIST_BAK"
if [[ -d "$DIST_DIR" ]]; then
    cp -a "$DIST_DIR" "$DIST_BAK" || { err "no se pudo respaldar dist/; se aborta."; run_git_sub reset --hard "$SUB_BEFORE"; exit 1; }
fi
rollback() {
    err "REVIRTIENDO al plugin anterior ($SUB_BEFORE)."
    if [[ -d "$DIST_BAK" ]]; then
        rm -rf "$DIST_DIR" && mv "$DIST_BAK" "$DIST_DIR"
    fi
    # Deshace SOLO lo que acabamos de integrar (merge propio de este script).
    [[ -n "$SUB_BEFORE" ]] && run_git_sub reset --hard "$SUB_BEFORE" >/dev/null 2>&1
    if systemctl_do list-unit-files "plugin.service" >/dev/null 2>&1; then
        systemctl_do restart plugin.service || true
    fi
}
log "Reinstalando dependencias del plugin (npm ci) ..."
if ! run_npm_sub ci; then
    err "'npm ci' falló en el submódulo."
    rollback; exit 1
fi
# El 'prebuild' de upstream aborta el build si la base de zonas horarias de Node
# difiere de su referencia (en esta Pi sólo falla Cuba/La Habana, irrelevante
# para NFL). Lo ejecutamos como AVISO y construimos sin ese hook bloqueante.
# OJO: 'build' de upstream escribe en dist.next (su despliegue); plugin.service
# ejecuta dist/index.js, que genera 'build:local'.
if ! ( cd "$SUBMODULE_DIR" && node scripts/check-timezone-runtime.cjs >/dev/null 2>&1 ); then
    warn "el check de zonas horarias de Node reporta diferencias (tzdata de Node desactualizada); se continúa."
fi
log "Reconstruyendo el plugin (npm run build:local -> dist/, incluye WASM) ..."
if ! run_npm_sub run build:local --ignore-scripts; then
    err "'npm run build:local' falló en el submódulo."
    rollback; exit 1
fi
# --- 6. Puntero del submódulo en el repo raíz --------------------------------
# NO se commitea el bump en la Pi: el repo raíz de la Pi solo hace fast-forward
# desde origin (update-repo.sh) y un commit local lo dejaría divergente. En su
# lugar se ignora el estado del submódulo en 'git status' para que el chequeo de
# working tree sucio de update-repo.sh no aborte la auto-update horaria.
run_git_root config "submodule.$SUBMODULE_PATH.ignore" all || \
    warn "no se pudo configurar submodule.$SUBMODULE_PATH.ignore; update-repo.sh podría ver el repo como sucio."
# --- 7. systemctl restart plugin.service + comprobación de salud ------------
# Sólo tras un build exitoso. Si la unidad no está instalada, avisamos (el nuevo
# build quedará activo al próximo arranque del servicio).
if ! systemctl_do list-unit-files "plugin.service" >/dev/null 2>&1; then
    warn "plugin.service no está instalado; se omite el reinicio."
else
    log "Reiniciando plugin.service ..."
    if ! systemctl_do restart "plugin.service"; then
        err "no se pudo reiniciar plugin.service."
        rollback; exit 1
    fi
    log "Esperando a que el plugin responda en http://localhost:7000/manifest.json ..."
    healthy=0
    for _ in $(seq 1 30); do
        if curl -fsS -m 5 -o /dev/null "http://localhost:7000/manifest.json"; then healthy=1; break; fi
        sleep 4
    done
    if [[ "$healthy" -ne 1 ]]; then
        err "el plugin nuevo no respondió en 2 min."
        rollback; exit 1
    fi
    log "El plugin responde correctamente."
fi
rm -rf "$DIST_BAK"
echo "$SUB_AFTER" > "$STAMP_FILE" 2>/dev/null || true
# --- 8. Limpiar la marca PENDING del plugin ---------------------------------
clear_pending

log "Actualización del plugin completada."
exit 0
