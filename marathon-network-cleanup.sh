#!/usr/bin/env bash
set -Eeuo pipefail

# Remove the marathon DHCP/DNS service and restore the saved NetworkManager
# profile settings. The marathon profile is deliberately NOT reactivated:
# this allows the user to switch to their ordinary Wi-Fi/network immediately.

STATE_DIR=/var/lib/marathon-network
STATE_FILE="$STATE_DIR/state"
DNSMASQ_CONF=/etc/marathon-network-dnsmasq.conf
UNIT_FILE=/etc/systemd/system/marathon-dnsmasq.service
SERVICE=marathon-dnsmasq.service

log() { printf '[marathon-network] %s\n' "$*"; }
die() { printf '[marathon-network] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die 'Запусти скрипт через sudo.'
[[ -f "$STATE_FILE" ]] || die "Не найден файл состояния $STATE_FILE. Возможно, настройка не выполнялась этим скриптом."
command -v nmcli >/dev/null || die 'Не найден nmcli / NetworkManager.'

# State file is created by setup with printf %q.
# shellcheck disable=SC1090
source "$STATE_FILE"

systemctl disable --now "$SERVICE" 2>/dev/null || true
rm -f "$UNIT_FILE" "$DNSMASQ_CONF" /run/marathon-dnsmasq.pid
systemctl daemon-reload

# Remove only firewall rules created by this script.
if command -v ufw >/dev/null 2>&1 && ufw status numbered >/dev/null 2>&1; then
    mapfile -t RULES < <(ufw status numbered 2>/dev/null |
        sed -nE '/marathon-network/s/^\[ *([0-9]+)\].*/\1/p' | sort -rn)
    for number in "${RULES[@]}"; do
        ufw --force delete "$number" >/dev/null || true
    done
fi

if nmcli connection show "$PROFILE" >/dev/null 2>&1; then
    log "Возвращаю исходные IPv4-настройки профиля «$PROFILE»."
    nmcli connection modify "$PROFILE" \
        connection.autoconnect "$OLD_AUTOCONNECT" \
        ipv4.method "$OLD_METHOD" \
        ipv4.addresses "$OLD_ADDRESSES" \
        ipv4.gateway "$OLD_GATEWAY" \
        ipv4.dns "$OLD_DNS" \
        ipv4.never-default "$OLD_NEVER_DEFAULT" \
        ipv4.ignore-auto-dns "$OLD_IGNORE_AUTO_DNS"

    # Disconnect the marathon profile instead of bringing it back up.
    # This avoids reconnecting to the isolated AP when the user wants their
    # ordinary network. The user can then select the normal profile in NM.
    nmcli connection down "$PROFILE" 2>/dev/null || true
else
    log "Профиль «$PROFILE» не найден; его настройки восстановить не удалось."
fi

rm -f "$STATE_FILE" "$STATE_DIR/leases"
rmdir "$STATE_DIR" 2>/dev/null || true

log 'DHCP/DNS марафона и правила UFW удалены; настройки профиля восстановлены.'
log 'Профиль marathon оставлен отключённым. Теперь подключись к обычной сети через меню NetworkManager.'
log 'Перезагрузка не требуется.'
