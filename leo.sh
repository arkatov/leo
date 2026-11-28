#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C
dir=/etc/leo/ports
unit=/etc/systemd/system/leo-port@.service
blue='' green='' yellow='' reset=''
if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
    blue=$'\033[1;36m' green=$'\033[1;32m' yellow=$'\033[1;33m' reset=$'\033[0m'
fi
heading() { printf '\n%s━━ %s ━━%s\n' "$blue" "$1" "$reset"; }
warn() { printf '%s%s%s\n' "$yellow" "$*" "$reset" >&2; }
ask() { read -r -p "$1 " "$2" || exit 0; }
yes() { local answer; ask 'Продолжить? [д/N]' answer; [[ $answer == д || $answer == y ]]; }
port_ok() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
ip_ok() {
    local octet
    [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    for octet in $1; do
        [[ $octet == 0 || $octet != 0* ]] && (( 10#$octet <= 255 )) || return 1
    done
}
package() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -qx 'install ok installed' && return
    apt-get update && apt-get install -y "$1"
}
prepare_ports() {
    package rinetd || return 1
    install -d -m 755 "$dir" || return 1
    cat > "$unit" <<'UNIT' || return 1
[Unit]
Description=LEO port relay %i
After=network.target

[Service]
ExecStart=/usr/sbin/rinetd -f -c /etc/leo/ports/%i.conf
DynamicUser=yes
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
RuntimeDirectory=leo-%i
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
}
list_managed_ports() {
    local file id service state
    heading 'Пробросы LEO'
    local files=("$dir"/*.conf)
    if [[ ! -e ${files[0]} ]]; then echo 'В LEO нет сохранённых правил.'; return; fi
    for file in "${files[@]}"; do
        id=${file##*/}; id=${id%.conf}; service="leo-port@$id"
        state=$(systemctl is-active "$service")
        printf '  %-12s %-10s ' "$id" "$state"
        awk '$1=="0.0.0.0"{printf ":%s → %s:%s\n",$2,$3,$4}' "$file"
    done
}
list_ports() {
    list_managed_ports
    heading 'Системные пробросы IPv4 · iptables DNAT'
    command -v iptables >/dev/null || { warn 'iptables недоступен.'; return 1; }
    iptables -t nat -S | awk '
        $1 == "-A" && / -j DNAT / {
            addr="*"; port="*"; proto="all"; dest=""
            for (i=3; i<NF; i++) {
                if ($i=="-d") addr=$(i+1)
                if ($i=="-p") proto=$(i+1)
                if ($i=="--dport" || $i=="--dports") port=$(i+1)
                if ($i=="--to-destination") dest=$(i+1)
            }
            sub(/\/32$/, "", addr)
            printf "  %-10s %-4s %s:%s → %s\n", $2, proto, addr, port, dest
            found++
        }
        END { if (!found) print "  В таблице NAT нет правил DNAT." }'
}
ufw_active() { command -v ufw >/dev/null && ufw status | grep -Fx 'Status: active' >/dev/null; }
remove_one() {
    local id=$1 profile="LEO-$1"
    if [[ -e /etc/ufw/applications.d/$profile ]]; then
        ufw --force delete allow "$profile" || return 1
        rm -f "/etc/ufw/applications.d/$profile" || return 1
    fi
    systemctl disable --now "leo-port@$id.service" || return 1
    rm -f "$dir/$id.conf"
}
add_ports() (
    local port proto target ip dest p id sockets profile pid attempt
    local -a protocols added=()
    ask 'Входной порт (1–65535):' port
    port_ok "$port" || { warn 'Некорректный порт.'; return 1; }
    ask 'Протокол [1 TCP / 2 UDP / 3 оба]:' proto
    case $proto in 1|tcp) protocols=(tcp);; 2|udp) protocols=(udp);; 3|оба) protocols=(tcp udp);; *) return 1;; esac
    ask 'IPv4 и порт назначения (например 192.0.2.10:443):' target
    ip=${target%:*}; dest=${target##*:}
    [[ $target == *:* ]] && ip_ok "$ip" && port_ok "$dest" || { warn 'Проверьте IPv4 и порт.'; return 1; }
    for p in "${protocols[@]}"; do
        sockets=$(ss -Han"${p:0:1}" "sport = :$port") || return 1
        [[ ! -e $dir/$port-$p.conf && -z $sockets && ! -e /etc/ufw/applications.d/LEO-$port-$p ]] || {
            warn "Порт $port/$p уже используется."; return 1; }
    done
    prepare_ports || return 1
    rollback() { for id in "${added[@]}"; do remove_one "$id" || warn "Проверьте правило $id."; done; }
    trap rollback EXIT
    trap 'exit 1' INT TERM
    for p in "${protocols[@]}"; do
        id="$port-$p"; profile="LEO-$id"; added+=("$id")
        printf 'pidlogfile /run/leo-%s/rinetd.pid\n0.0.0.0 %s/%s %s %s/%s\n' "$id" "$port" "$p" "$ip" "$dest" "$p" > "$dir/$id.conf" || return 1
        systemctl enable --now "leo-port@$id.service" || return 1
        for attempt in {1..20}; do
            pid=$(systemctl show -p MainPID --value "leo-port@$id")
            [[ $pid != 0 ]] && ss -Hlnp"${p:0:1}" "sport = :$port" | grep -F "pid=$pid," >/dev/null && break
            sleep .1
        done
        ss -Hlnp"${p:0:1}" "sport = :$port" | grep -F "pid=$pid," >/dev/null || return 1
        if ufw_active; then
            printf '[%s]\ntitle=LEO %s\ndescription=LEO port relay\nports=%s/%s\n' "$profile" "$id" "$port" "$p" > "/etc/ufw/applications.d/$profile" || return 1
            ufw allow "$profile" || return 1
        fi
    done
    trap - EXIT INT TERM
)
delete_port() {
    local id
    list_managed_ports
    ask 'ID для удаления (например 8443-tcp):' id
    [[ $id =~ ^([0-9]+)-(tcp|udp)$ && -f $dir/$id.conf ]] || { warn 'Нет такого правила.'; return 1; }
    yes || return 0
    remove_one "$id"
}
updates() {
    package unattended-upgrades || return 1
    cat > /etc/apt/apt.conf.d/99leo-security <<'APT' || return 1
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
#clear Unattended-Upgrade::Allowed-Origins;
#clear Unattended-Upgrade::Origins-Pattern;
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};
APT
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
}
disk() {
    heading 'Диски · всего / занято / свободно'
    df -h -x tmpfs -x devtmpfs -x squashfs || return 1
    heading 'Журналы и кэш APT'
    journalctl --disk-usage && du -sh /var/log /var/cache/apt/archives || return 1
    heading 'Пакеты для автоудаления, включая устаревшие ядра'
    apt-get -s autoremove
}
clean_disk() {
    disk || return 1
    echo 'Очистить кэш скачанных пакетов и сократить архив журнала до 64 МБ?'
    yes || return 0
    apt-get clean && journalctl --rotate --vacuum-size=64M || return 1
    echo 'Удалить перечисленные APT неиспользуемые пакеты?'
    yes || return 0
    apt-get autoremove
}
limit_logs() {
    echo 'Установить лимиты journald: 64 МБ на диске, 16 МБ в памяти, хранение до 7 дней?'
    yes || return 0
    install -d /etc/systemd/journald.conf.d || return 1
    printf '[Journal]\nSystemMaxUse=64M\nRuntimeMaxUse=16M\nMaxRetentionSec=7day\n' > /etc/systemd/journald.conf.d/99-leo.conf || return 1
    systemctl restart systemd-journald && journalctl --rotate --vacuum-size=64M --vacuum-time=7d
}
main() {
    [[ $EUID == 0 ]] || { warn 'Запустите через sudo.'; return 1; }
    source /etc/os-release || return 1
    case "$ID/$VERSION_ID" in ubuntu/24.*|ubuntu/26.*) ;; *) warn 'Требуется Ubuntu 24.x или 26.x.'; return 1;; esac
    exec </dev/tty || return 1
    exec 9>/run/leo-menu.lock || return 1
    flock -n 9 || { warn 'Меню уже открыто в другой сессии.'; return 1; }
    local choice
    while true; do
        heading "LEO  ·  Ubuntu $VERSION_ID  ·  $(hostname -s)"
        printf '%s\n' '  1  Пробросить порт' '  2  Посмотреть пробросы' '  3  Удалить проброс' \
            '  4  Включить автообновления безопасности' '  5  Диски и кандидаты на очистку' \
            '  6  Очистить диск' '  7  Ограничить размер журналов' '  0  Выход'
        ask 'Выберите действие ›' choice
        case $choice in
            1) add_ports;; 2) list_ports;; 3) delete_port;; 4) updates;;
            5) disk;; 6) clean_disk;; 7) limit_logs;; 0|q) return 0;;
            *) warn 'Введите номер из меню.'; continue;;
        esac
        if (( $? )); then warn 'Не удалось завершить действие. Подробности выше.'
        else printf '%sГотово.%s\n' "$green" "$reset"; fi
    done
}
if [[ ${BASH_SOURCE[0]:-} == "$0" || -z ${BASH_SOURCE[0]:-} ]]; then main; fi
