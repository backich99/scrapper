#!/usr/bin/env bash
#
# 12-plugin-update-timer.sh — Instala la actualización automática del plugin.
#
# Crea plugin-update.service (oneshot, ejecuta setup/update-plugin.sh) y
# plugin-update.timer, que lo lanza 2 min después de cada arranque y todos los
# días a las 03:00. Idempotente.
#
#   sudo bash setup/12-plugin-update-timer.sh [usuario]
#
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    echo "Este script debe ejecutarse como root (usa: sudo bash $0)" >&2
    exit 1
fi

TARGET_USER="${1:-karlos}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

if [[ ! -f "$SCRIPT_DIR/update-plugin.sh" ]]; then
    echo "No se encontró $SCRIPT_DIR/update-plugin.sh" >&2
    exit 1
fi

echo "==> Instalando plugin-update.service y plugin-update.timer ..."
sed -e "s|__USER__|$TARGET_USER|g" \
    -e "s|__PROJECT_DIR__|$PROJECT_DIR|g" \
    "$SCRIPT_DIR/plugin-update.service" > /etc/systemd/system/plugin-update.service
cp "$SCRIPT_DIR/plugin-update.timer" /etc/systemd/system/plugin-update.timer

systemctl daemon-reload
systemctl enable --now plugin-update.timer

echo
echo "==> Plugin se actualizará 2 min tras el arranque y cada día a las 03:00."
echo "    Próximos disparos:  systemctl list-timers plugin-update.timer"
echo "    Logs:               journalctl -u plugin-update.service -f"
echo "    Forzar a mano:      sudo systemctl start plugin-update.service"
