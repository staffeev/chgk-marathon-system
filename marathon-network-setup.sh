#!/usr/bin/env bash
set -Eeuo pipefail

# Configure the selected adapter for the isolated marathon LAN.
# Usage: sudo ./marathon-network-setup.sh --adapter wifi|ethernet

STATE_DIR=/var/lib/marathon-network
STATE_FILE="$STATE_DIR/state"
DNSMASQ_CONF=/etc/marathon-network-dnsmasq.conf
UNIT_FILE=/etc/systemd/system/marathon-dnsmasq.service
SERVICE=marathon-dnsmasq.service
LAN_IP=192.168.3.2
LAN_CIDR=192.168.3.2/24

log() { printf '[marathon-network] %s\n' "$*"; }
die() { printf '[marathon-network] ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die 'Запусти скрипт через sudo.'
command -v nmcli >/dev/null || die 'Не найден nmcli / NetworkManager.'
command -v systemctl >/dev/null || die 'Не найден systemctl.'

ADAPTER=""
while (($#)); do
    case "$1" in
        --adapter)
            (($# >= 2)) || die 'После --adapter укажи wifi или ethernet.'
            ADAPTER=$2
            shift 2
            ;;
        -h|--help)
            echo "Использование: sudo $0 --adapter wifi|ethernet"
            exit 0
            ;;
        *) die "Неизвестный аргумент: $1" ;;
    esac
done

case "$ADAPTER" in
    wifi)     NM_TYPE=wifi; PROFILE_HINT=marathon ;;
    ethernet) NM_TYPE=ethernet; PROFILE_HINT="Wired connection 1" ;;
    *) die 'Нужно указать --adapter wifi или --adapter ethernet.' ;;
esac

[[ ! -e "$STATE_FILE" ]] || die "Уже есть сохранённая конфигурация ($STATE_FILE). Сначала запусти marathon-network-cleanup.sh."

# Select a physical adapter by type regardless of whether it currently has an
# IP address or is in the connected state. DHCP may be disabled on the router.
DEVICE=$(nmcli -t -f DEVICE,TYPE device status |
    awk -F: -v t="$NM_TYPE" '$2==t && $1 !~ /^p2p-/ {print $1; exit}')
[[ -n "$DEVICE" ]] || die "Не найден физический интерфейс типа $NM_TYPE."

# Prefer the profile currently associated with the device. If it is not active,
# use the known saved profile name; this is what lets us set the static IP
# BEFORE attempting to activate the connection.
# Prefer the dedicated marathon profile by name. This matters when the
# laptop is currently connected to its ordinary Wi-Fi network: setup must
# switch to the saved marathon AP profile, not rewrite the ordinary profile.
PROFILE=""
if nmcli connection show "$PROFILE_HINT" >/dev/null 2>&1; then
    PROFILE=$PROFILE_HINT
else
    ACTIVE_PROFILE=$(nmcli -g GENERAL.CONNECTION device show "$DEVICE" 2>/dev/null | head -n1 || true)
    if [[ -n "$ACTIVE_PROFILE" && "$ACTIVE_PROFILE" != "--" ]]; then
        PROFILE=$ACTIVE_PROFILE
    else
        # Fallback: use the only saved profile of the requested connection type.
        if [[ "$NM_TYPE" == wifi ]]; then
            mapfile -t CANDIDATES < <(nmcli -t -f NAME,TYPE connection show | awk -F: '$2=="802-11-wireless" {sub(/^[^:]*:/,""); print}')
        else
            mapfile -t CANDIDATES < <(nmcli -t -f NAME,TYPE connection show | awk -F: '$2=="802-3-ethernet" {sub(/^[^:]*:/,""); print}')
        fi
        ((${#CANDIDATES[@]} == 1)) && PROFILE=${CANDIDATES[0]}
    fi
fi
[[ -n "$PROFILE" ]] || die "Не удалось выбрать профиль NetworkManager для $DEVICE. Для Wi-Fi ожидается сохранённый профиль «marathon», для Ethernet — «Wired connection 1»."
nmcli connection show "$PROFILE" >/dev/null 2>&1 || die "Профиль NetworkManager «$PROFILE» не найден."

PROFILE_TYPE=$(nmcli -g connection.type connection show "$PROFILE")
if [[ "$NM_TYPE" == wifi && "$PROFILE_TYPE" != "802-11-wireless" ]]; then
    die "Профиль «$PROFILE» не является Wi-Fi-профилем."
elif [[ "$NM_TYPE" == ethernet && "$PROFILE_TYPE" != "802-3-ethernet" ]]; then
    die "Профиль «$PROFILE» не является Ethernet-профилем."
fi

# Refuse to overwrite an address already used by another interface.
if ip -o -4 addr show | awk -v ip="$LAN_CIDR" -v dev="$DEVICE" '$4==ip && $2!=dev {found=1} END{exit !found}'; then
    die "$LAN_CIDR уже назначен другому интерфейсу. Сначала устраните конфликт."
fi

get_prop() {
    local value
    value=$(nmcli -g "$2" connection show "$1" 2>/dev/null | paste -sd, - || true)
    [[ "$value" == "--" ]] && value=""
    printf '%s' "$value"
}

OLD_METHOD=$(get_prop "$PROFILE" ipv4.method)
OLD_ADDRESSES=$(get_prop "$PROFILE" ipv4.addresses)
OLD_GATEWAY=$(get_prop "$PROFILE" ipv4.gateway)
OLD_DNS=$(get_prop "$PROFILE" ipv4.dns)
OLD_NEVER_DEFAULT=$(get_prop "$PROFILE" ipv4.never-default)
OLD_IGNORE_AUTO_DNS=$(get_prop "$PROFILE" ipv4.ignore-auto-dns)
OLD_AUTOCONNECT=$(get_prop "$PROFILE" connection.autoconnect)

# Earlier manual marathon setup may already have left this exact static IP.
# Treat it as temporary and restore DHCP during cleanup.
if [[ "$OLD_METHOD" == manual && ",$OLD_ADDRESSES," == *,192.168.3.2/24,* ]]; then
    log 'Найдена прежняя настройка 192.168.3.2/24; при очистке верну DHCP.'
    OLD_METHOD=auto
    OLD_ADDRESSES=""
    OLD_GATEWAY=""
    OLD_DNS=""
    OLD_NEVER_DEFAULT=no
    OLD_IGNORE_AUTO_DNS=no
fi

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
{
    printf 'ADAPTER=%q\n' "$ADAPTER"
    printf 'DEVICE=%q\n' "$DEVICE"
    printf 'PROFILE=%q\n' "$PROFILE"
    printf 'OLD_METHOD=%q\n' "$OLD_METHOD"
    printf 'OLD_ADDRESSES=%q\n' "$OLD_ADDRESSES"
    printf 'OLD_GATEWAY=%q\n' "$OLD_GATEWAY"
    printf 'OLD_DNS=%q\n' "$OLD_DNS"
    printf 'OLD_NEVER_DEFAULT=%q\n' "$OLD_NEVER_DEFAULT"
    printf 'OLD_IGNORE_AUTO_DNS=%q\n' "$OLD_IGNORE_AUTO_DNS"
    printf 'OLD_AUTOCONNECT=%q\n' "$OLD_AUTOCONNECT"
} > "$STATE_FILE"
chmod 600 "$STATE_FILE"

on_error() {
    local rc=$?
    if ((rc != 0)); then
        log 'Настройка прервалась. Состояние сохранено; выполни marathon-network-cleanup.sh для отката.'
    fi
    exit "$rc"
}
trap on_error EXIT

# IMPORTANT ORDER:
# 1) Set static IP in the NetworkManager profile.
# 2) Activate the profile, so the interface comes up with 192.168.3.2
#    without needing a DHCP server on the Huawei router.
log "Сначала назначаю $LAN_CIDR интерфейсу $DEVICE через профиль «$PROFILE»."
nmcli connection modify "$PROFILE" \
    connection.autoconnect yes \
    ipv4.method manual \
    ipv4.addresses "$LAN_CIDR" \
    ipv4.gateway "" \
    ipv4.dns "" \
    ipv4.never-default yes \
    ipv4.ignore-auto-dns yes

nmcli connection up "$PROFILE" ifname "$DEVICE"

# Wait until the static address is actually present before starting dnsmasq.
for _ in {1..20}; do
    if ip -o -4 addr show dev "$DEVICE" | awk -v ip="$LAN_CIDR" '$4==ip {found=1} END{exit !found}'; then
        break
    fi
    sleep 1
done
ip -o -4 addr show dev "$DEVICE" | awk -v ip="$LAN_CIDR" '$4==ip {found=1} END{exit !found}' ||
    die "Интерфейс $DEVICE не получил $LAN_CIDR. DHCP/DNS не запускались."

if ! command -v dnsmasq >/dev/null 2>&1; then
    command -v apt-get >/dev/null || die 'dnsmasq-base не установлен, apt-get недоступен.'
    apt-get update
    apt-get install -y dnsmasq-base
fi

cat > "$DNSMASQ_CONF" <<CFG
# Dedicated DHCP + DNS for the isolated marathon network.
interface=$DEVICE
listen-address=$LAN_IP
bind-dynamic

port=53
domain-needed
bogus-priv
no-resolv
no-hosts

host-record=marathon.itmo,$LAN_IP

dhcp-authoritative
dhcp-range=192.168.3.100,192.168.3.200,255.255.255.0,12h
dhcp-option=option:dns-server,$LAN_IP
dhcp-option=option:router
dhcp-leasefile=$STATE_DIR/leases
CFG

cat > "$UNIT_FILE" <<UNIT
[Unit]
Description=DHCP and DNS for the isolated marathon network
Wants=network-online.target
After=NetworkManager.service network-online.target

[Service]
Type=simple
ExecStartPre=/usr/sbin/dnsmasq --test --conf-file=$DNSMASQ_CONF
ExecStart=/usr/sbin/dnsmasq --keep-in-foreground --conf-file=$DNSMASQ_CONF --pid-file=/run/marathon-dnsmasq.pid
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now "$SERVICE"

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow in on "$DEVICE" to any port 67 proto udp comment 'marathon-network'
    ufw allow in on "$DEVICE" from 192.168.3.0/24 to any port 53 proto udp comment 'marathon-network'
    ufw allow in on "$DEVICE" from 192.168.3.0/24 to any port 53 proto tcp comment 'marathon-network'
    ufw allow in on "$DEVICE" from 192.168.3.0/24 to any port 80 proto tcp comment 'marathon-network'
    ufw allow in on "$DEVICE" from 192.168.3.0/24 to any port 3000 proto tcp comment 'marathon-network'
fi

trap - EXIT
log 'Готово.'
log "Интерфейс: $DEVICE; профиль: $PROFILE; адрес сервера: $LAN_IP"
log 'DHCP: 192.168.3.100–192.168.3.200; DNS: 192.168.3.2; домен: marathon.itmo'
log 'На Huawei AX3 DHCP должен быть выключен.'
log 'Для возврата обычной сети выполни: sudo ./marathon-network-cleanup.sh'
