#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C
readonly LEO_VERSION=1.8.3
dir=/etc/leo/ports
unit=/etc/systemd/system/leo-port@.service
action_color='' title_color='' white='' green='' yellow='' reset=''
if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
    action_color=$'\033[1;96m' title_color=$'\033[1;92m' white=$'\033[1;97m' green=$'\033[1;32m' yellow=$'\033[1;33m' reset=$'\033[0m'
fi
heading() { printf '\n%s◆ %s%s\n' "$title_color" "$1" "$reset"; }
warn() { printf '%s%s%s\n' "$yellow" "$*" "$reset" >&2; }
ask() {
    printf '\n%s❯ %s%s ' "$action_color" "$1" "$reset" >&2
    read -r "$2" || exit 0
}
ask_action() {
    ask 'Действие (Enter или q — назад):' "$1"
    [[ -n ${!1} && ${!1} != q ]]
}
action_rows() {
    local item
    for item in "$@"; do
        printf '  %s%2s%s  %s\n' "$white" "${item%%  *}" "$reset" "${item#*  }"
    done
}
yes() {
    local answer
    while true; do
        ask 'Продолжить? (y/n)' answer
        case $answer in
            Y|y) return 0;;
            N|n|'') return 1;;
            *) warn 'Введите y или n.';;
        esac
    done
}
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
    echo "Устанавливаю пакет $1…" >&2
    apt-get -o APT::Update::Error-Mode=any update &&
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 install -y "$1" </dev/null &&
        dpkg-query -W -f='${Status}' "$1" | grep -qx 'install ok installed'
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
    local nat
    for nat in "$dir"/*.json; do
        [[ -f $nat ]] || break
        id=${nat##*/}; id=${id%.json}
        printf '  %s  DNAT  %s  %s\n' "$id" "$(systemctl is-active "leo-nat@$id")" "$(systemctl is-enabled "leo-nat@$id")"
    done
    local files=("$dir"/*.conf)
    if [[ ! -e ${files[0]} ]]; then [[ -f $nat ]] || echo 'В LEO нет сохранённых правил.'; return 0; fi
    for file in "${files[@]}"; do
        id=${file##*/}; id=${id%.conf}; service="leo-port@$id"
        state=$(systemctl is-active "$service")
        printf '  %-12s %-10s ' "$id" "$state"
        awk '$1=="0.0.0.0"{printf ":%s → %s:%s\n",$2,$3,$4}' "$file"
    done
}
show_iptables() {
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
            printf "  %-10s  %-3s  %-21s → %s\n", $2, toupper(proto), addr ":" port, dest
            found++
        }
        END { if (!found) print "  В таблице NAT нет правил DNAT." }'
}
# Keep the helper embedded so the GitHub one-line launcher remains self-contained.
nat_helper() {
    cat <<'PYTHON'
#!/usr/bin/python3
import json
import os
import shlex
import subprocess
import sys
from pathlib import Path

action, filename = sys.argv[1:3]
path = Path(filename)
old = json.loads(path.read_text())
chain = old[1]
spec = old[2:]
tag = ["-m", "comment", "--comment", "leo:" + path.stem]
jump = spec.index("-j")
owned = spec.copy()
if "--comment" in owned:
    owned[owned.index("--comment") + 1] = tag[-1]
else:
    owned[jump:jump] = tag
base = ["iptables", "-w", "5", "-t", "nat"]

def run(*args):
    subprocess.run(base + list(args), check=True)

def exists(rule):
    return subprocess.run(base + ["-C", chain] + rule).returncode == 0

def saved_without(rule):
    saved = Path("/etc/iptables/rules.v4")
    if not saved.exists():
        return
    lines = saved.read_bytes().splitlines(keepends=True)
    keep = []
    table = ""
    for line in lines:
        text = line.decode().strip()
        if text.startswith("*"):
            table = text
        if table == "*nat" and text.startswith("-A ") and shlex.split(text) == rule:
            continue
        keep.append(line)
    if keep != lines:
        import tempfile
        with tempfile.NamedTemporaryFile(dir=saved.parent, delete=False) as f:
            f.writelines(keep)
            os.fchmod(f.fileno(), saved.stat().st_mode & 0o777)
            os.fchown(f.fileno(), saved.stat().st_uid, saved.stat().st_gid)
        os.replace(f.name, saved)

if action == "start":
    if exists(spec):
        if not exists(owned):
            rules = subprocess.check_output(base + ["-S", chain], text=True)
            rows = [shlex.split(x) for x in rules.splitlines() if x.startswith("-A ")]
            run("-R", chain, str(rows.index(old) + 1), *owned)
        else:
            run("-D", chain, *spec)
    elif not exists(owned):
        run("-A", chain, *owned)
elif action == "delete":
    saved_without(old)
    saved_without(["-A", chain] + owned)
    if exists(owned):
        run("-D", chain, *owned)
PYTHON
}
offer_ufw() {
    local id=$1 p=$2 port=$3 ip=${4:-} dest=${5:-} iface=${6:-} bind=${7:-0.0.0.0/0}
    command -v ufw >/dev/null || { echo 'UFW не установлен.'; return 0; }
    local status
    status=$(ufw status) || return 1
    local profile="LEO-$id" ruleport=$port
    local -a rule
    if [[ -n $ip ]]; then
        if awk -v ip="$ip" -v port="$dest/$p" -v iface="$iface" '
            $1==ip && $2==port && / ALLOW FWD / {
                for(i=3;i<=NF;i++) if($i=="FWD" && $(i+1)=="Anywhere" &&
                    (i+1==NF || ($(i+2)=="on" && $(i+3)==iface))) found=1
            } END {exit !found}' <<< "$status"; then
            echo "UFW: уже есть разрешение пересылки к $ip:$dest/$p."
            return 0
        fi
        rule=(route allow)
        [[ -z $iface ]] || rule+=(in on "$iface")
        rule+=(to "$ip" app "$profile")
        ruleport=$dest
    else
        rule=(allow to "$bind" app "$profile")
    fi
    printf '  UFW · %s\n' "${status%%$'\n'*}"
    if [[ -z $ip && $status == "Status: active"* ]]; then
        echo "UFW · применяю разрешение $port/$p для проброса."
        if awk -v port="$port/$p" '$1==port && $2=="ALLOW" && $3=="Anywhere" {ok=1} END{exit !ok}' <<< "$status"; then return 0; fi
    else
        printf 'Разрешить %s/%s в UFW для %s? При выключенном UFW правило сохранится.\n' "$ruleport" "$p" "${ip:-$bind}"
        yes || return 0
    fi
    [[ ! -e /etc/ufw/applications.d/$profile ]] || { warn "Профиль $profile уже существует."; return 1; }
    printf '[%s]\ntitle=LEO %s\ndescription=LEO port relay\nports=%s/%s\n' "$profile" "$id" "$ruleport" "$p" > "/etc/ufw/applications.d/$profile" || return 1
    printf '%s\n' "${rule[@]}" > "$dir/$id.ufw" || return 1
    if ! ufw "${rule[@]}"; then
        warn "Ошибка UFW. Проверьте профиль $profile и состояние правил."
        return 1
    fi
}
sync_ports() {
    command -v iptables >/dev/null || return 0
    local rows proto port target iface config service id
    rows=$(iptables -t nat -S PREROUTING | python3 -c '
import collections, ipaddress, json, shlex, sys
groups = collections.defaultdict(list)
for line in sys.stdin:
    a = shlex.split(line)
    def val(k): return a[a.index(k)+1] if k in a else ""
    if a[:2] != ["-A","PREROUTING"] or val("-j") != "DNAT": continue
    proto, port = val("-p"), val("--dport")
    if proto not in ("tcp","udp") or not port.isdecimal(): continue
    groups[proto,port].append(a)
for (proto,port), rules in groups.items():
    if len(rules)>1:
        print("Несколько правил для "+port+"/"+proto+" · только просмотр",file=sys.stderr)
        continue
    a=rules[0]
    if val("--comment").startswith("leo:"): continue
    target=val("--to-destination")
    try:
        ip, dest=target.split(":")
        ipaddress.IPv4Address(ip)
        if not dest.isdecimal() or not 0<int(dest)<=65535: continue
    except ValueError: continue
    print(proto,port,target,val("-i") or "*",json.dumps(a),sep="|")') || return 1
    [[ -n $rows ]] || return 0
    history_start "Импорт DNAT" || return 1
    prepare_nat || return 1
    # Keep stdin on the terminal for nested UFW prompts.
    while IFS="|" read -r -u 3 proto port target iface config; do
        port_ok "$port" || continue
        id="$port-$proto"; service="leo-nat@$id.service"
        if [[ -f $dir/$id.conf ]] || { [[ -f $dir/$id.json ]] && [[ $(cat "$dir/$id.json") != "$config" ]]; }; then
            warn "$port/$proto: конфликт с конфигурацией LEO · только просмотр"; continue
        fi
        local tmp
        tmp=$(mktemp "$dir/.nat.XXXXXXXX") || return 1
        printf '%s\n' "$config" > "$tmp" && mv "$tmp" "$dir/$id.json" || return 1
        systemctl enable "$service" && systemctl restart "$service" || return 1
        printf 'Под управлением LEO: %s/%s → %s\n' "$port" "$proto" "$target"
        if [[ ! -f $dir/$id.ufw ]]; then
            [[ $iface != '*' ]] || iface=''
            offer_ufw "$id" "$proto" "$port" "${target%:*}" "${target##*:}" "$iface" || return 1
        fi
    done 3<<< "$rows"
}
prepare_nat() {
    install -d -m 755 "$dir" /usr/local/lib/leo || return 1
    nat_helper > /usr/local/lib/leo/nat.py || return 1
    cat > /etc/systemd/system/leo-nat@.service <<'UNIT' || return 1
[Unit]
Description=LEO IPv4 DNAT %i
After=netfilter-persistent.service ufw.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/python3 /usr/local/lib/leo/nat.py start /etc/leo/ports/%i.json

[Install]
WantedBy=multi-user.target
UNIT
    systemctl daemon-reload
}
port_activity() {
    heading 'Локальные порты · соединения сейчас'
    ss -H -antup | awk '
        function port(endpoint) {sub(/^.*:/,"",endpoint); return endpoint}
        $1=="tcp" && $2=="ESTAB" {count[port($5)]++; total++}
        ($1=="tcp" && $2=="LISTEN") || ($1=="udp" && $2=="UNCONN") {
            n++; proto[n]=$1; addr[n]=$5; proc[n]=$7
            sub(/^[[:space:]]+/,"",proc[n])
        }
        END {
            printf "  TCP ESTABLISHED всего: %d (включая исходящие)\n",total
            print "  Протокол  Локальный адрес               Связей на порту   Процесс"
            for(i=1;i<=n;i++) printf "  %-8s  %-28s  %-16s  %s\n",toupper(proto[i]),addr[i],
                (proto[i]=="udp"?"—":count[port(addr[i])]+0),(proc[i]==""?"—":proc[i])
        }' || return 1
    heading 'Пробросы DNAT · активные потоки'
    local -a reader
    if [[ -r /proc/net/nf_conntrack ]]; then reader=(cat /proc/net/nf_conntrack)
    elif command -v conntrack >/dev/null; then reader=(conntrack -L)
    else echo '  Статистика недоступна: отсутствует источник conntrack.'; return 0; fi
    "${reader[@]}" 2>/dev/null | awk '
        {
            proto=""; state=""; dst=""; dport=""; src=""; sport=""; seen=0
            for(i=1;i<=NF;i++){
                if($i=="tcp" || $i=="udp") proto=$i
                if($i=="ESTABLISHED") state=$i
                split($i,f,"=")
                if(f[1]=="src"){seen++; if(seen==2) src=f[2]}
                if(f[1]=="dst" && seen==1) dst=f[2]
                if(f[1]=="dport" && seen==1) dport=f[2]
                if(f[1]=="sport" && seen==2) sport=f[2]
            }
            if(src!="" && dport!="" && (dst!=src || dport!=sport) && (proto=="udp" || (proto=="tcp" && state!="")))
                counts[toupper(proto)"  " dst "  :" dport " → " src "  :" sport]++
        }
        END {for(k in counts) {found++; printf "  %s  ·  %d\n",k,counts[k]} if(!found) print "  В выборке нет активных потоков DNAT."}' ||
        warn 'Не удалось прочитать статистику conntrack.'
}
list_ports() {
    port_activity || return 1
    list_managed_ports
    if command -v iptables >/dev/null; then show_iptables || return 1; fi
    if command -v nft >/dev/null; then
        heading 'nftables · DNAT и redirect'
        nft -n list ruleset 2> >(sed '/^# Warning: table .* is managed by iptables-nft, do not touch!$/d' >&2) | awk '
            $1=="table" {table=$2 "/" $3}
            /[[:space:]](dnat|redirect)([[:space:]]|$)/ {
                if ($1=="#") next
                sub(/^[[:space:]]+/, "")
                gsub(/counter packets [0-9]+ bytes [0-9]+ /, "")
                printf "  %-10s  %s\n", table, $0
            }'  || return 1
    fi
    if [[ -r /etc/rinetd.conf ]]; then
        awk '/^[[:space:]]*[^#[:space:]]/ && NF>=4 {print "rinetd:",$1,$2,"→",$3,$4}' /etc/rinetd.conf
    fi
    return 0
}
remove_ufw() {
    local id=$1 profile="LEO-$1"
    local -a rule=(allow "$profile")
    if [[ -f $dir/$id.ufw ]]; then mapfile -t rule < "$dir/$id.ufw"; fi
    if [[ -e /etc/ufw/applications.d/$profile ]]; then
        ufw --force delete "${rule[@]}" || return 1
        rm -f "/etc/ufw/applications.d/$profile" "$dir/$id.ufw" || return 1
    fi
}
remove_one() {
    local id=$1
    remove_ufw "$id" || return 1
    systemctl disable --now "leo-port@$id.service" || return 1
    rm -f "$dir/$id.conf"
}
add_ports() (
    local port proto target ip dest p id sockets profile pid _
    local -a protocols added=()
    ask 'Входной порт (1–65535):' port
    port_ok "$port" || { warn 'Некорректный порт.'; return 1; }
    heading 'Протокол'
    action_rows '1  TCP' '2  UDP' '3  TCP и UDP'
    ask_action proto || return 0
    case $proto in 1|tcp) protocols=(tcp);; 2|udp) protocols=(udp);; 3|оба) protocols=(tcp udp);; *) return 1;; esac
    ask 'IPv4 и порт назначения (например 192.0.2.10:443):' target
    ip=${target%:*}; dest=${target##*:}
    [[ $target == *:* ]] && ip_ok "$ip" && port_ok "$dest" || { warn 'Проверьте IPv4 и порт.'; return 1; }
    for p in "${protocols[@]}"; do
        if command -v iptables >/dev/null; then
            local matches
            matches=$(iptables -t nat -S | awk -v p="$p" -v port="$port" '
                / -j DNAT / {
                    proto=""; dport=""
                    for (i=1;i<NF;i++) {
                        if ($i=="-p") proto=$(i+1)
                        if ($i=="--dport") dport=$(i+1)
                    }
                    if (proto==p && dport==port) print
                }') || return 1
            if [[ -n $matches ]]; then
                warn "Для $port/$p уже есть DNAT. Он уже отображается в разделе пробросов."
                return 1
            fi
        fi
        sockets=$(ss -Han"${p:0:1}" "sport = :$port") || return 1
        [[ ! -e $dir/$port-$p.conf && ! -e $dir/$port-$p.json && -z $sockets && ! -e /etc/ufw/applications.d/LEO-$port-$p ]] || {
            warn "Порт $port/$p уже используется."; return 1; }
    done
    history_start "Добавление $port/$proto → $target" || return 1
    prepare_ports || return 1
    rollback() { for id in "${added[@]}"; do remove_one "$id" || warn "Проверьте правило $id."; done; }
    trap rollback EXIT
    trap 'exit 1' INT TERM
    for p in "${protocols[@]}"; do
        id="$port-$p"; profile="LEO-$id"; added+=("$id")
        printf 'pidlogfile /run/leo-%s/rinetd.pid\n0.0.0.0 %s/%s %s %s/%s\n' "$id" "$port" "$p" "$ip" "$dest" "$p" > "$dir/$id.conf" || return 1
        systemctl enable --now "leo-port@$id.service" || return 1
        for _ in {1..20}; do
            pid=$(systemctl show -p MainPID --value "leo-port@$id")
            [[ $pid != 0 ]] && ss -Hlnp"${p:0:1}" "sport = :$port" | grep -F "pid=$pid," >/dev/null && break
            sleep .1
        done
        ss -Hlnp"${p:0:1}" "sport = :$port" | grep -F "pid=$pid," >/dev/null || return 1
        systemctl is-enabled --quiet "leo-port@$id.service" || return 1
    done
    for p in "${protocols[@]}"; do offer_ufw "$port-$p" "$p" "$port" || return 1; done
    trap - EXIT INT TERM
)
ports_menu() {
    local file id target choice selected
    local -a ids labels
    tracked Порты sync_ports || warn 'Импорт завершён не полностью. Доступны сохранённые пробросы и просмотр правил.'
    while true; do
        heading 'Проброс портов'
        ids=(); labels=()
        for file in "$dir"/*.conf "$dir"/*.json; do
            [[ -f $file ]] || continue
            id=${file##*/}; id=${id%.*}
            if [[ $file == *.json ]]; then
                target=$(python3 -c 'import json,sys; a=json.load(open(sys.argv[1])); print(a[a.index("--to-destination")+1])' "$file") || return 1
            else
                target=$(awk '$1=="0.0.0.0"{split($4,p,"/"); print $3 ":" p[1]}' "$file") || return 1
            fi
            ids+=("$id"); labels+=("${id%-*}/${id##*-} → $target")
            printf '  %s[%d]%s  %s\n' "$white" "${#ids[@]}" "$reset" "${labels[${#labels[@]}-1]}"
        done
        (( ${#ids[@]} )) || echo '  Управляемых пробросов нет.'
        action_rows '1  Добавить проброс' '2  Удалить по номеру' '3  Все правила и соединения'
        ask_action choice || return 0
        case $choice in
            '') return 0;;
            1) tracked Порты add_ports || warn 'Добавление не завершено.';;
            2) (( ${#ids[@]} )) || continue
               ask 'Номер проброса для удаления (Enter или q — назад):' selected
               [[ -n $selected && $selected != q ]] || continue
               if [[ ! $selected =~ ^[1-9][0-9]{0,5}$ ]] || (( selected > ${#ids[@]} )); then
                   warn 'Выберите номер из списка.'; continue
               fi
               echo "Удалить ${labels[selected-1]} и отключить автозапуск?"
               if yes; then tracked Порты delete_port "${ids[selected-1]}" || return 1; fi;;
            3) list_ports || return 1;;
            *) warn 'Введите номер действия.';;
        esac
    done
}
delete_port() {
    local id=$1
    history_start "Удаление $id" || return 1
    if [[ -f $dir/$id.json ]]; then
        remove_ufw "$id" && python3 /usr/local/lib/leo/nat.py delete "$dir/$id.json" &&
            systemctl disable --now "leo-nat@$id.service" && rm "$dir/$id.json" || return 1
    else
        remove_one "$id" || return 1
    fi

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
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer || return 1
    echo 'Автообновления безопасности включены. Установить также доступные обновления пакетов текущего выпуска Ubuntu?'
    yes || return 0
    apt-get -o DPkg::Lock::Timeout=120 update &&
        DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 -o Dpkg::Options::=--force-confold --with-new-pkgs -y upgrade || return 1
    [[ ! -f /run/reboot-required ]] || echo 'Для применения обновлений требуется перезагрузка.'
}
clean_disk() {
    heading 'Диски · всего / занято / свободно'
    df -h -x tmpfs -x devtmpfs -x squashfs || return 1
    heading 'Что можно очистить'
    echo 'Кэш APT и архивы журнала systemd. Для сравнения показан полный размер /var/log.'
    journalctl --disk-usage && du -sh /var/log /var/cache/apt/archives || return 1
    heading 'Пакеты для автоудаления, включая устаревшие ядра'
    apt-get -s autoremove || return 1
    local disk_action
    action_rows '1  Что занимает место' '2  Перейти к очистке'
    ask_action disk_action || return 0
    case $disk_action in 1) disk_usage_report; return;; 2) ;; *) return 1;; esac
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
ssh_history() (
    heading 'Попытки входа по SSH · последние 30 дней'
    local report
    report=$(mktemp) || return 1
    trap 'rm -f "$report"' EXIT
    journalctl --quiet --no-pager --since '30 days ago' -o short-iso \
        -t sshd -t sshd-session -t sshd-auth | awk -v report="$report" '
        NR==1 {first=$1}
        /sshd[^: ]*\[[0-9]+\]: (Accepted|Failed) / {
            for (i=3; i<=NF; i++) if ($i=="Accepted" || $i=="Failed") break
            ok=($i=="Accepted"); if (ok) accepted++; else failed++
            method=$(i+1); user=$(i+3)
            if (user=="invalid" && $(i+4)=="user") user=$(i+5)
            addr="?"
            for (j=NF; j>i; j--) if ($j=="from") {addr=$(j+1); break}
            gsub(/[[:cntrl:]]/, "?", user); gsub(/[[:cntrl:]]/, "?", addr)
            printf "%s  %-6s %-20s %-40s %s\n", $1, (ok?"Успех":"Отказ"), user, addr, method > report
        }
        END {
            if(first) print "Первая доступная запись sshd за период:",first
            print "Успешных:",accepted+0,"  Отклонённых:",failed+0
        }' || return 1
    echo 'Сводка по сохранившимся записям systemd-journal. Очистка журнала сокращает историю.'
    if [[ -s $report ]]; then
        echo 'Показать время, пользователя, IP и метод для каждой попытки?'
        yes || return 0
        if command -v less >/dev/null; then LESSSECURE=1 less -FX "$report"; else cat "$report"; fi
    fi
)
# Return success only when the NAT snapshot rules out a dependency.
nat_port_clear() {
    python3 -c '
import re, sys
port, proto = int(sys.argv[1]), sys.argv[2]
for line in sys.stdin:
    if not re.search(r"\b(DNAT|REDIRECT|dnat|redirect)\b", line):
        continue
    protocols = set(re.findall(r"\b(tcp|udp)\b", line))
    if protocols and proto not in protocols:
        continue
    # A set, map or computed port needs inspection of its full definition.
    line = re.sub(r"! -i \S+|iifname != \"[^\"]+\"", "", line)
    if any(x in line for x in ("@", "{", " map ", " vmap ", "!")):
        sys.exit(1)
    match = re.search(r"(?:--dports?|\bdport)\s+(\d+(?:[:-]\d+)?(?:,\d+(?:[:-]\d+)?)*)\b", line)
    if not match:
        sys.exit(1)
    numbers = match[1].split(",")
    target = re.search(r"(?:--to-destination|dnat to)\s+[^\s]+:(\d+(?:-\d+)?)\b", line)
    if target:
        numbers.append(target[1])
    for item in numbers:
        bounds = list(map(int,re.split("[:-]",item)))
        if bounds[0] <= port <= bounds[-1]:
            sys.exit(1)
' "$1" "$2"
}
firewall_port_clear() {
    local port=$1 proto=$2 sockets rules tool sshcfg connection=${SSH_CONNECTION:-}
    if [[ -e $dir/$port-$proto.conf || -e $dir/$port-$proto.json ]]; then
        warn 'Этот порт принадлежит пробросу LEO. Для управления используйте пункт 4.'; return 1
    fi
    sockets=$(ss -Hlnp"${proto:0:1}" "sport = :$port") || return 1
    if [[ $proto == tcp ]]; then
        sshcfg=$(/usr/sbin/sshd -T 2>/dev/null) || {
            [[ ! -x /usr/sbin/sshd ]] || { warn 'Не удалось проверить конфигурацию SSH.'; return 1; }
        }
        if [[ $port == "${connection##* }" || $sockets == *'"sshd"'* ]] ||
            grep -Fxq "port $port" <<< "$sshcfg"; then
            warn 'Это порт SSH. Правила доступа к нему защищены.'; return 1
        fi
    fi
    if [[ $sockets == *'"docker-proxy"'* || $sockets == *'"rinetd"'* || $sockets == *'"rootlesskit"'* ]]; then
        warn 'Порт занят сетевым прокси. Проверьте его публикацию или проброс.'; return 1
    fi
    for tool in iptables ip6tables nft; do
        command -v "$tool" >/dev/null || continue
        if [[ $tool == nft ]]; then
            rules=$(nft -n list ruleset 2> >(sed '/managed by iptables-nft, do not touch!/d' >&2)) || return 1
        else
            rules=$("$tool" -t nat -S) || return 1
        fi
        if ! nat_port_clear "$port" "$proto" <<< "$rules"; then
            warn "Обнаружен связанный или неоднозначный проброс в $tool. Правила UFW сохранены."; return 1
        fi
    done
}
port_report() {
    local spec port proto result tool mappings destinations ip dest
    ask 'Порт/протокол, например 222/tcp (Enter или q — назад):' spec
    [[ -n $spec && $spec != q ]] || return 0
    port=${spec%/*}; proto=${spec##*/}
    port_ok "$port" && [[ $proto == tcp || $proto == udp ]] || { warn 'Введите порт/tcp или порт/udp.'; return 1; }
    heading "$spec · слушатели на хосте"
    result=$(ss -Hlnp"${proto:0:1}" "sport = :$port") || return 1
    echo "${result:-  Слушателей нет.}"
    if [[ $proto == tcp ]]; then
        ss -Hnt state established "sport = :$port" | awk 'END{print "  Установленные локальные соединения:",NR}' || return 1
    fi
    heading 'UFW · явные правила для порта'
    if command -v ufw >/dev/null; then
        ufw status numbered | awk -v p="$spec" '/^Status:/ || index(" "$0" "," "p" "){print}' || return 1
        echo '  Профили, диапазоны и политика по умолчанию проверяются в полном списке UFW.'
    else echo '  UFW не установлен.'; fi
    heading 'Docker · публикации на хосте'
    if command -v docker >/dev/null; then
        timeout 5 docker --host unix:///var/run/docker.sock ps --format '{{.Names}} {{.Ports}}' |
            awk -v p="$port" -v proto="$proto" '{for(i=2;i<=NF;i++){
                split($i,a,"->"); if(!a[2])continue; sub(/,$/,"",a[2]); split(a[2],t,"/")
                sub(/^.*:/,"",a[1]); split(a[1],b,"-")
                if(t[2]==proto && p+0>=b[1]+0 && p+0<=(b[2]?b[2]:b[1])+0){print; break}
            }}' || warn 'Docker недоступен.'
    else echo '  Docker не установлен.'; fi
    heading 'Назначения · простые пробросы'
    destinations=''
    if [[ -f $dir/$port-$proto.conf ]]; then
        destinations=$(awk -v p="$spec" '$2==p {split($4,a,"/"); print $3 ":" a[1]}' "$dir/$port-$proto.conf")
    fi
    for tool in iptables ip6tables; do
        command -v "$tool" >/dev/null || continue
        mappings=$("$tool" -t nat -S | awk -v p="$port" -v proto="$proto" '
            / -j DNAT / {pr="";pt="";dst=""; for(i=1;i<NF;i++){
            if($i=="-p")pr=$(i+1); if($i=="--dport")pt=$(i+1); if($i=="--to-destination")dst=$(i+1)
            } if(pr==proto && pt==p) print dst}') || return 1
        destinations+=$'\n'"$mappings"
    done
    destinations=$(printf '%s\n' "$destinations" | awk 'NF && !seen[$0]++')
    [[ -n $destinations ]] || { echo '  Совпадений в LEO и iptables не найдено.'; return 0; }
    printf '  %s\n' "$destinations"
    [[ $proto == tcp ]] || return 0
    while IFS= read -r result; do
        ip=${result%:*}; dest=${result##*:}
        ip_ok "$ip" && port_ok "$dest" || continue
        if timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$ip" "$dest" 2>/dev/null; then
            printf '  %s · TCP-соединение с сервера установлено\n' "$result"
        else printf '  %s · TCP-соединение установить не удалось\n' "$result"; fi
    done <<< "$destinations"
}
disk_usage_report() {
    local path
    ask 'Каталог или точка монтирования [Enter — /, q — назад]:' path
    [[ $path != q ]] || return 0
    path=${path:-/}
    [[ $path == /* && -d $path ]] || { warn 'Укажите существующий абсолютный путь.'; return 1; }
    heading "Крупнейшие каталоги · $path"
    du -x -h --max-depth=1 -- "$path" | sort -hr | sed -n '1,16p' || return 1
    journalctl --disk-usage
    printf '  Кэш APT: '; du -sh /var/cache/apt/archives
    if command -v docker >/dev/null; then
        heading 'Docker · образы, контейнеры и тома'
        timeout 30 docker --host unix:///var/run/docker.sock system df || warn 'Статистика Docker недоступна.'
    fi
}
health_report() {
    heading 'Требует внимания'
    local failed alerts
    failed=$(systemctl --failed --type=service --no-legend --plain --no-pager) || return 1
    alerts=$(df -P -x tmpfs -x devtmpfs -x squashfs | awk 'NR>1 && $5+0>=85 {print "  Диск",$6,"заполнен на",$5}') || return 1
    if [[ -n $failed ]]; then printf '%s\n' "$failed" | awk '{print "  Сбой службы:",$1}'; fi
    [[ -z $alerts ]] || echo "$alerts"
    local memory
    memory=$(awk '/^MemTotal:/{t=$2}/^MemAvailable:/{a=$2} END{if(t && a/t<0.10) print "  Доступно меньше 10% RAM."}' /proc/meminfo) || return 1
    [[ -z $memory ]] || echo "$memory"
    if [[ -e /run/reboot-required ]]; then echo '  После обновлений требуется перезагрузка.'
    elif [[ -z $alerts$failed$memory ]]; then echo '  Проверки дисков, RAM и служб пройдены.'; fi
}
dot_report() {
    heading 'DoT · проверка ответа через TLS'
    python3 - <<'PYDOT'
import os, socket, ssl, struct, time
ctx = ssl.create_default_context()
for host, ip in [("dns.google","8.8.8.8"),("dns.google","8.8.4.4"),("one.one.one.one","1.1.1.1"),("one.one.one.one","1.0.0.1")]:
    start = time.monotonic()
    ident = os.urandom(2)
    query = ident + bytes.fromhex("01000001000000000000") + b"\x07example\x03org\x00\x00\x01\x00\x01"
    try:
        with socket.create_connection((ip,853),timeout=3) as tcp, ctx.wrap_socket(tcp,server_hostname=host) as tls, tls.makefile("rb") as reader:
            tls.sendall(struct.pack("!H",len(query)) + query)
            length, = struct.unpack("!H",reader.read(2))
            response = reader.read(length)
            if len(response)!=length or length<12 or response[:2]!=ident or not response[2]&128 or response[3]&15 or response[6:8]==b"\x00\x00":
                raise ValueError("нет успешного DNS-ответа")
        print(f"  {ip:9} {host:16} OK · {(time.monotonic()-start)*1000:.0f} мс",flush=True)
    except (OSError,ValueError,struct.error) as e:
        print(f"  {ip:9} {host:16} ошибка · {e}",flush=True)
PYDOT
}


history_engine() {
    python3 - "$@" <<'PYHISTORY'
import base64, difflib, json, os, re, shlex, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

operation, area, folder = sys.argv[1:4]
folder = Path(folder)
paths = {
    "SSH": ["/etc/ssh/sshd_config.d/00-leo-access.conf"],
    "DNS": ["/etc/systemd/resolved.conf.d/99-leo-dot.conf", "/etc/resolv.conf", "/etc/systemd/resolved.conf.d/.leo-resolv.conf.original"],
    "UFW": ["/etc/ufw/user.rules", "/etc/ufw/user6.rules"]
}
run = subprocess.run
def output(*cmd):
    return subprocess.check_output(cmd,text=True)
def chain():
    return [shlex.split(x)[2:] for x in output("iptables","-w","5","-t","nat","-S","PREROUTING").splitlines() if x.startswith("-A ")]
def snapshot():
    files = list(map(Path,paths.get(area,paths["UFW"])))
    units = {}
    if area=="Порты":
        files.append(Path("/etc/iptables/rules.v4"))
        files.extend(Path("/etc/ufw/applications.d").glob("LEO-*"))
        for p in Path("/etc/leo/ports").glob("*"):
            if not re.fullmatch(r"[0-9]+-(tcp|udp)\.(conf|json|ufw)",p.name): continue
            files.append(p)
            if p.suffix==".ufw": continue
            name=("leo-nat@" if p.suffix==".json" else "leo-port@")+p.stem+".service"
            units[name]=[run(["systemctl",op,"--quiet",name]).returncode==0 for op in ("is-enabled","is-active")]
    data={}
    for p in files:
        if area=="DNS" and p.is_symlink():
            data[str(p)]={"link":os.readlink(p)}
            continue
        if p.is_symlink(): raise ValueError(f"Символическая ссылка: {p}")
        if not p.exists(): continue
        st=p.stat()
        data[str(p)]=[base64.b64encode(p.read_bytes()).decode(),stat.S_IMODE(st.st_mode),st.st_uid,st.st_gid]
    ufw_active=output("ufw","status").splitlines()[0] if area in ("UFW","Порты") and shutil.which("ufw") else ""
    return {"ufw":ufw_active,"files":data,"units":units,"chain":chain() if area=="Порты" and shutil.which("iptables") else []}

def restore(fr,to):
    for unit in fr["units"].keys()-to["units"].keys():
        run(["systemctl","disable","--now",unit],check=True)
    for name in fr["files"].keys() | to["files"].keys():
        record=to["files"].get(name)
        if fr["files"].get(name)==record: continue
        p=Path(name)
        if record is None: p.unlink(missing_ok=True); continue
        if isinstance(record,dict):
            with tempfile.TemporaryDirectory(dir=p.parent) as tmp:
                link=Path(tmp)/"link"
                link.symlink_to(record["link"])
                os.replace(link,p)
            continue
        with tempfile.NamedTemporaryFile(dir=p.parent,delete=False) as f:
            f.write(base64.b64decode(record[0]))
            os.fchown(f.fileno(),record[2],record[3])
            os.fchmod(f.fileno(),record[1])
        os.replace(f.name,p)
    if area=="SSH":
        run(["/usr/sbin/sshd","-t"],check=True)
        run(["systemctl","reload","ssh.service"],check=True)
    if area=="DNS":
        run(["systemctl","restart","systemd-resolved.service"],check=True)
        run(["timeout","12","getent","ahostsv4","example.org"],check=True,stdout=subprocess.DEVNULL)
    if area in ("Порты","UFW") and any(fr["files"].get(str(p))!=to["files"].get(str(p)) for p in paths["UFW"]):
        run(["ufw","reload"],check=True)
    if area=="Порты":
        for unit,(enabled,active) in to["units"].items():
            stem=unit.split("@")[1].removesuffix(".service")
            config="/etc/leo/ports/"+stem+(".json" if unit.startswith("leo-nat") else ".conf")
            if fr["units"].get(unit)==[enabled,active] and fr["files"].get(config)==to["files"].get(config): continue
            run(["systemctl","enable" if enabled else "disable",unit],check=True)
            run(["systemctl","restart" if active else "stop",unit],check=True)
        if shutil.which("iptables"):
            current=chain()
            desired=to["chain"]
            # Preserve common chains/jumps; remove and insert only differing entries.
            match=difflib.SequenceMatcher(None,list(map(tuple,current)),list(map(tuple,desired)),autojunk=False)
            for tag,i,j,k,l in reversed(match.get_opcodes()):
                if tag=="equal": continue
                for n in range(j-1,i-1,-1):
                    run(["iptables","-w","5","-t","nat","-D","PREROUTING",str(n+1)],check=True)
                for n,rule in enumerate(desired[k:l],start=i+1):
                    run(["iptables","-w","5","-t","nat","-I","PREROUTING",str(n),*rule],check=True)

try:
    state=snapshot()
    if operation in ("before","after"):
        (folder/operation).write_text(json.dumps(state,sort_keys=True))
    else:
        before=json.loads((folder/"before").read_text())
        after=json.loads((folder/"after").read_text())
        source,target=(after,before) if operation=="undo" else (before,after)
        if state!=source: sys.exit("Конфликт: состояние изменилось. Отмена остановлена.")
        try:
            restore(source,target)
            if snapshot()!=target: raise ValueError("проверка состояния после отката не прошла")
        except Exception:
            restore(snapshot(),source)
            raise
except (ValueError,OSError,subprocess.SubprocessError) as exc:
    sys.exit(str(exc))
PYHISTORY
}
history_start() {
    local root=/var/lib/leo/history
    install -d -m 700 "$root" || return 1
    local entry
    entry=$(mktemp -d "$root/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXXXX") || return 1
    printf '%s\n' "$entry" > "$history_pointer" || return 1
    printf '%s\n' "$history_area" > "$entry/area" &&
        printf '%s\n' "$1" > "$entry/action" &&
        history_engine before "$history_area" "$entry"
}
tracked() (
    local history_area=$1 area=$1 history_pointer entry rc=0
    shift
    command -v python3 >/dev/null || package python3 || return 1
    history_pointer=$(mktemp) || return 1
    trap 'rm -f "$history_pointer"' EXIT
    "$@" || rc=$?
    [[ -s $history_pointer ]] || return "$rc"
    entry=$(cat "$history_pointer")
    [[ -f $entry/before ]] || return 1
    history_engine after "$area" "$entry" || return 1
    if cmp -s "$entry/before" "$entry/after"; then
        rm -f "$entry"/{before,after,area,action} && rmdir "$entry"
    else echo "Запись в истории: ${entry##*/} · $area"; fi
    return "$rc"
)
history_menu() {
    local root=/var/lib/leo/history entry area pick
    local -a entries=()
    heading 'История изменений · UTC'
    for entry in "$root"/*; do
        [[ -f $entry/after ]] || continue
        entries+=("$entry")
        printf '  %s%2d%s  %s  ·  %s%s\n' "$white" "${#entries[@]}" "$reset" "${entry##*/}" "$(cat "$entry/area") · $(cat "$entry/action")" "$(if [[ -e $entry/undone ]]; then echo ' · отменено'; fi)"
    done
    (( ${#entries[@]} )) || { echo '  Изменений пока нет.'; return 0; }
    ask 'Номер операции для отката (Enter или q — назад):' pick
    [[ -n $pick && $pick != q ]] || return 0
    [[ $pick =~ ^[1-9][0-9]{0,6}$ ]] && ((pick<=${#entries[@]})) || return 1
    entry=${entries[pick-1]}; area=$(cat "$entry/area")
    [[ ! -e $entry/undone ]] || { echo 'Уже отменено.'; return 0; }
    echo "Вернуть состояние до операции «$area»?"
    yes || return 0
    local timer=''
    if [[ $area == SSH ]]; then
        timer="leo-history-ssh-${entry##*/}-$RANDOM"
        { declare -f history_engine; printf '%s\n' 'history_engine redo SSH "$1"'; } > "$entry/ssh-guard" || return 1
        systemd-run --quiet --unit="$timer" --on-active=2min /bin/bash "$entry/ssh-guard" "$entry" || return 1
    fi
    history_engine undo "$area" "$entry" || return 1
    if [[ -n $timer ]]; then
        printf 'Проверьте новый вход. Сохранить откат? (y/n) ' >&2
        local answer
        if ! read -rt 90 answer || [[ $answer != [yY] ]]; then
            history_engine redo "$area" "$entry" || return 1
            systemctl stop "$timer.timer"; return
        fi
        systemctl stop "$timer.timer" || return 1
    fi
    touch "$entry/undone"
}

enable_firewall() {
    local connection=${SSH_CONNECTION:-} extra
    local sshport=${connection##* }
    port_ok "$sshport" || { warn 'Не удалось определить порт текущего SSH-подключения.'; return 1; }
    ask 'Дополнительный входящий порт/протокол (Enter — только SSH, q — назад):' extra
    [[ $extra != q ]] || return 0
    if [[ -n $extra ]]; then
        [[ $extra =~ ^[0-9]+/(tcp|udp)$ ]] && port_ok "${extra%/*}" || return 1
    fi
    echo "Включить UFW с доступом $sshport/tcp ${extra:+и $extra} и существующими правилами?"
    yes || return 0
    package ufw && ufw insert 1 allow "$sshport/tcp" || return 1
    [[ -z $extra ]] || ufw allow "$extra" || return 1
    ufw --force enable || return 1
    local result
    result=$(ufw status numbered) || return 1
    printf '%s\n' "$result"
    [[ $result == 'Status: active'* ]]
}

firewall_menu() {
    port_activity || return 1
    if command -v docker >/dev/null; then
        heading 'Docker · контейнер и порты'
        timeout 5 docker --host unix:///var/run/docker.sock ps --format '  {{.Names}}  {{.Ports}}' || warn 'Docker недоступен.'
    fi
    list_managed_ports
    if command -v iptables >/dev/null; then show_iptables || return 1; fi
    heading 'UFW · входящие соединения и пересылка'
    local status mode port proto snapshot ids id marker
    status='UFW не установлен.'
    if command -v ufw >/dev/null; then status=$(ufw status numbered) || return 1; fi
    printf '%s\n' "$status"
    if [[ $status == 'Status: active'* ]]; then
        action_rows '1  Разрешить' '2  Блокировать' '3  Снять правило по номеру'
    fi
    [[ $status == 'Status: active'* ]] || action_rows '5  Включить UFW с сохранением доступа по SSH'
    action_rows '4  Проверить конкретный порт'
    ask_action mode || return 0
    if [[ $mode == 5 && $status != 'Status: active'* ]]; then enable_firewall; return; fi
    if [[ $mode == 4 ]]; then port_report; return; fi
    [[ $status == 'Status: active'* ]] || return 1
    case $mode in 1|2|3) ;; *) return 1;; esac
    local selected row rule_pattern
    if [[ $mode == 3 ]]; then
        ask 'Номер строки UFW для удаления (Enter или q — назад):' selected
    else
        ask 'Номер строки UFW или новый порт/протокол (Enter или q — назад):' selected
    fi
    [[ -n $selected && $selected != q ]] || return 0
    if [[ $selected =~ ^[1-9][0-9]{0,5}$ ]]; then
        rule_pattern="^\[[[:space:]]*$selected\][[:space:]]+"
        row=$(grep -E "$rule_pattern" <<< "$status") || { warn 'Такой строки UFW нет.'; return 1; }
        local port_pattern="${rule_pattern}([0-9]+)/(tcp|udp)[[:space:]]+(\(v6\)[[:space:]]+)?(ALLOW|DENY|REJECT|LIMIT)[[:space:]]+IN[[:space:]]"
        [[ $row =~ $port_pattern ]] || { warn 'Выберите входящее правило с одним портом TCP/UDP. Маршрутные и составные правила защищены.'; return 1; }
        port=${BASH_REMATCH[1]}; proto=${BASH_REMATCH[2]}
    elif [[ $mode != 3 && $selected == */* ]]; then
        port=${selected%/*}; proto=${selected##*/}
    else
        warn 'Введите номер существующей строки UFW.'; return 1
    fi
    port_ok "$port" && [[ $proto == tcp || $proto == udp ]] || return 1
    firewall_port_clear "$port" "$proto" || return 1
    if [[ $mode == 3 ]]; then
        printf 'Удалить только эту строку UFW?\n  %s\n' "$row"
        yes || return 0
        snapshot=$(ufw status numbered) || return 1
        [[ $(grep -E "$rule_pattern" <<< "$snapshot") == "$row" ]] || {
            warn 'Список UFW изменился. Выберите правило заново.'; return 1; }
        history_start "Снятие $row" || return 1
        ufw --force delete "$selected" && ufw status numbered
        return
    fi
    marker="leo-firewall-$port-$proto"
    if [[ $mode == 1 ]]; then
        echo "Добавить разрешение для всех источников на $port/$proto в конец списка UFW?"
    else
        echo "Блокировать новые входящие подключения со всех адресов на $port/$proto первым правилом UFW?"

    fi
    yes || return 0
    snapshot=$(ufw status numbered) || return 1
    ids=$(awk -v tag="$marker" '$NF==tag && /^\[/ {x=$0;sub(/^\[[ ]*/,"",x);sub(/\].*/,"",x);print x}' <<< "$snapshot" | sort -rn)
    if [[ -n $ids ]]; then
        warn 'Для этого порта уже есть правило LEO. Сначала снимите его действием 3.'; return 1
    else
        # UFW can replace the comment of an equivalent rule. Preserve its ownership.
        local action=ALLOW
        [[ $mode == 1 ]] || action=DENY
        if awk -v p="$port/$proto" -v a="$action" '
            {sub(/^\[[ ]*[0-9]+\][ ]*/,""); gsub(/ \(v6\)/,"")}
            $1==p && $2==a && ($3=="IN" ? $4 : $3)=="Anywhere"{found=1}
            END{exit !found}' <<< "$snapshot"; then
            echo 'Такое правило уже существует. Действие определяет порядок правил UFW.'; return 0
        fi
        history_start "$action $port/$proto" || return 1
        if [[ $mode == 1 ]]; then ufw allow "$port/$proto" comment "$marker" || return 1
        else ufw insert 1 deny "$port/$proto" comment "$marker" || return 1; fi
    fi
    ufw status numbered
}

dns_menu() (
    heading 'DNS · системный резолвер'
    local service=systemd-resolved.service folder=/etc/systemd/resolved.conf.d
    local file="$folder/99-leo-dot.conf" marker='# Managed by LEO: Google DoT'
    local servers="8.8.8.8#dns.google 8.8.4.4#dns.google 1.1.1.1#one.one.one.one 1.0.0.1#one.one.one.one"
    local endpoint mode tmp global
    action_rows '1  Включить DoT · Google + резерв Cloudflare' '2  Убрать настройку LEO' '3  Проверить Google и Cloudflare по TLS'
    if command -v resolvectl >/dev/null; then resolvectl --no-pager status || warn 'Состояние резолвера недоступно.'; fi
    ask_action mode || return 0
    if [[ $mode == 3 ]]; then dot_report; return; fi
    case $mode in '') return 0;; 1|2) ;; *) return 1;; esac
    if [[ -L $file || ( -e $file && ! -f $file ) ]] ||
       { [[ -f $file ]] && ! grep -Fxq "$marker" "$file"; }; then
        warn "Путь $file занят сторонней конфигурацией."; return 1
    fi
    if [[ $mode == 1 ]]; then
        echo 'LEO сохранит текущий resolv.conf, при необходимости установит systemd-resolved и включит локальный DNS.'
        echo 'Основной DNS: 8.8.8.8 и 8.8.4.4, TLS с проверкой dns.google, исходящий TCP 853.'
        echo 'Резерв Cloudflare: 1.1.1.1 и 1.0.0.1, TLS с проверкой one.one.one.one.'
        echo 'Домены VPN и DNS с отдельной маршрутизацией могут использовать настройки интерфейса.'
    else
        [[ -f $file ]] || { echo 'Настройка LEO отсутствует.'; return 0; }
        echo 'Удалить настройку LEO и применить остальные параметры systemd-resolved?'
    fi
    yes || return 0
    history_start "Политика DoT · действие $mode" || return 1
    install -d "$folder" || return 1
    tmp=$(mktemp -d "$folder/.leo-dot.XXXXXXXX") || return 1
    local changed=0 backup="$folder/.leo-resolv.conf.original" stub=/run/systemd/resolve/stub-resolv.conf
    local had_backup=0 was_active=0 was_enabled=0
    [[ -e $backup || -L $backup ]] && had_backup=1
    systemctl is-active --quiet "$service" && was_active=1
    systemctl is-enabled --quiet "$service" && was_enabled=1
    cp -a /etc/resolv.conf "$tmp/resolv" || return 1
    finish_dns() {
        if (( changed )); then
            warn 'Восстанавливаю предыдущую конфигурацию DNS.'
            if [[ -f $tmp/previous ]]; then mv -f "$tmp/previous" "$file"; else rm -f "$file"; fi &&
                cp -a --remove-destination "$tmp/resolv" /etc/resolv.conf || { warn "Ошибка отката. Проверьте $tmp."; return 1; }
            if (( was_active )); then systemctl restart "$service"; else systemctl stop "$service"; fi
            (( was_enabled )) || systemctl disable "$service"
            (( had_backup )) || rm -f "$backup"
        fi
        rm -f "$tmp/new" "$tmp/previous" "$tmp/resolv" && rmdir "$tmp"
    }
    trap finish_dns EXIT
    trap 'exit 1' INT TERM HUP
    if [[ -f $file ]]; then cp -p "$file" "$tmp/previous" || return 1; fi
    if [[ $mode == 1 ]]; then
        printf '%s\n' "$marker" '[Resolve]' 'DNS=' "DNS=$servers" \
            'FallbackDNS=' 'Domains=~.' 'DNSOverTLS=yes' > "$tmp/new" || return 1
        chmod 644 "$tmp/new" || return 1
        changed=1
        if (( ! had_backup )); then cp -a "$tmp/resolv" "$backup" || return 1; fi
        if [[ $(systemctl show -p LoadState --value "$service") == not-found ]]; then
            package systemd-resolved || return 1
        fi
        systemctl enable --now "$service" || return 1
        mv -f "$tmp/new" "$file" || return 1
    else
        changed=1
        rm "$file" || return 1
    fi
    systemctl restart "$service" || return 1
    if [[ $mode == 1 ]]; then
        [[ -f $stub ]] && ln -sfnT "$stub" /etc/resolv.conf || return 1
        global=$(resolvectl --no-pager status | awk '/^Link [0-9]+/{links=1} !links') || return 1
        [[ $global == *'+DNSOverTLS'* && $global == *'~.'* ]] ||
            { warn 'Активные глобальные настройки отличаются от выбранных.'; return 1; }
        for endpoint in $servers; do
            [[ $global == *"$endpoint"* ]] || { warn "DNS-сервер $endpoint отсутствует."; return 1; }
        done
        timeout 15 resolvectl --cache=no --protocol=dns query example.org || return 1
    elif (( had_backup )); then
        cp -a --remove-destination "$backup" /etc/resolv.conf || return 1
    fi
    timeout 12 getent ahostsv4 example.org >/dev/null || return 1
    if [[ $mode == 2 ]]; then rm -f "$backup" || return 1; fi
    changed=0
    echo 'Настройки применены. Системный DNS-запрос выполнен.'
)

server_name() { hostname -f 2>/dev/null || hostname; }
swap_status() {
    heading 'Swap · подкачка'
    awk '/^SwapTotal:/ {total=$2} /^SwapFree:/ {free=$2}
         END {if(total) printf "  %.0f / %.0f МиБ занято  ·  %.0f МиБ свободно\n",(total-free)/1024,total/1024,free/1024;
              else print "  Подкачка выключена."}' /proc/meminfo
    swapon --show=NAME,TYPE,SIZE,USED,PRIO
}
swap_recommendation() {
    # Server baseline in GiB. Deduct active swap and reserve 1 GiB on disk.
    awk -v avail="$1" '
        /^MemTotal:/ {ram=$2/1048576}
        /^SwapTotal:/ {swap=$2/1048576}
        END {
            target=(ram<=2 ? 2 : (ram<=8 ? 4 : 8))
            need=target-swap
            size=int(need+0.99)
            capacity=int(avail/1073741824)-1
            if(size<=0) print 0
            else if(capacity<1) print -1
            else print (size<capacity ? size : capacity)
        }' /proc/meminfo
}
swap_space() {
    local parent=/var/lib/leo
    [[ -d $parent ]] || parent=/var/lib
    df -B1 --output=avail "$parent" | awk 'NR==2{print $1}'
}
swap_advice() {
    case $1 in
        -1) echo '  Для нового файла мало места: нужен запас 1 ГиБ после создания.';;
        0) echo '  Текущая подкачка покрывает базовый ориентир для этой RAM.';;
        *) printf '  Рекомендуемый дополнительный swap-файл: %s ГиБ.\n' "$1";;
    esac
}
swap_menu() (
    swap_status || return 1
    local dir=/var/lib/leo path=/var/lib/leo/swapfile service=var-lib-leo-swapfile.swap
    local unit="/etc/systemd/system/$service" size avail fs tmp
    if [[ -f $unit ]]; then
        if systemctl is-active --quiet "$service" && systemctl is-enabled --quiet "$service"; then
            echo '  Swap LEO активен, автозапуск включён.'; return 0
        fi
        echo 'Включить существующий swap-файл LEO и его автозапуск?'
    else
        [[ ! -e $path && ! -L $path ]] || { warn "Путь $path уже занят."; return 1; }
        local recommended
        avail=$(swap_space) || return 1
        recommended=$(swap_recommendation "$avail") || return 1
        swap_advice "$recommended"
        [[ $recommended != -1 ]] || return 0
        if (( recommended > 0 )); then
            ask "Размер в ГиБ [Enter — $recommended, 0 или q — назад]:" size
            size=${size:-$recommended}
        else
            ask 'Дополнительный размер в ГиБ (Enter или q — назад):' size
        fi
        [[ -n $size && $size != 0 && $size != q ]] || return 0
        [[ $size =~ ^[1-9][0-9]{0,3}$ ]] || { warn 'Введите целое число от 1 до 9999.'; return 1; }
        (( avail >= (size+1)*1073741824 )) || { warn 'После создания должен остаться хотя бы 1 ГиБ свободного места.'; return 1; }
        echo "Создать $path ($size ГиБ), включить подкачку и её автозапуск?"
    fi
    yes || return 0
    if [[ ! -f $unit ]]; then
        install -d "$dir" || return 1
        tmp=$(mktemp -d "$dir/.swap.XXXXXXXX") || return 1
        trap 'rm -f "$tmp/file" "$tmp/unit"; rmdir "$tmp"' EXIT
        fs=$(findmnt -n -o FSTYPE -T "$dir") || return 1
        if [[ $fs == btrfs ]]; then
            btrfs filesystem mkswapfile --size "${size}G" "$tmp/file" || return 1
        else
            (umask 077; dd if=/dev/zero of="$tmp/file" bs=1M count="$((size*1024))" status=progress) &&
                mkswap "$tmp/file" || return 1
        fi
        chmod 600 "$tmp/file" && ln "$tmp/file" "$path" && rm "$tmp/file" || return 1
        printf '[Unit]\nDescription=LEO swap\n[Swap]\nWhat=%s\n[Install]\nWantedBy=swap.target\n' "$path" > "$tmp/unit" &&
            install -m 644 "$tmp/unit" "$unit" || { rm -f "$path"; return 1; }
    fi
    systemctl daemon-reload && systemctl start "$service" || {
        local active_swap
        if [[ -n ${tmp:-} ]] && active_swap=$(swapon --noheadings --show=NAME) &&
            ! grep -Fxq "$path" <<< "$active_swap"; then
            rm -f "$unit" "$path"; systemctl daemon-reload
        fi
        return 1
    }
    systemctl enable "$service" && swap_status
)
login_users() {
    getent passwd | awk -F: '$7!="" && $7 !~ /\/(nologin|false|sync|halt|shutdown)$/ {print $1 "  ·  " $7}'
}
ssh_access() (
    heading 'Пользователи и доступ по SSH'
    login_users
    ask 'Имя пользователя, * — все учётные записи, Enter или q — назад:' account
    if [[ $account == '*' ]]; then
        getent passwd | awk -F: '{print $1 "  ·  UID " $3 "  ·  " $7}'
        ask 'Имя пользователя для просмотра ключей (Enter или q — назад):' account
    fi
    [[ -n $account && $account != q ]] || return 0
    [[ $account =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*[$]?$ ]] || return 1
    local entry uid home cfg files file count=0 prints client _ server sport context host
    entry=$(getent passwd "$account") || { warn 'Пользователь не найден.'; return 1; }
    IFS=: read -r _ _ uid _ _ home _ <<< "$entry"
    read -r client _ server sport <<< "${SSH_CONNECTION:-127.0.0.1 0 127.0.0.1 22}"
    host=$client
    context="user=$account,addr=$client,host=$host,laddr=$server,lport=$sport"
    cfg=$(/usr/sbin/sshd -T -C "$context") || return 1
    heading "SSH · $account"
    printf '%s\n' "$cfg" | awk '$1 ~ /^(authenticationmethods|passwordauthentication|pubkeyauthentication|permitrootlogin|kbdinteractiveauthentication|authorizedkeyscommand|trustedusercakeys)$/ {print "  "$0}'
    files=$(awk '$1=="authorizedkeysfile" {$1=""; print}' <<< "$cfg")
    local -a paths
    read -ra paths <<< "$files"
    for file in "${paths[@]}"; do
        [[ $file != none ]] || continue
        file=${file//%h/$home}; file=${file//%u/$account}; file=${file//%U/$uid}
        [[ $file == /* ]] || file="$home/$file"
        if prints=$(timeout 4 runuser -u "$account" -- ssh-keygen -E sha256 -lf "$file" 2>/dev/null); then
            printf '  %s\n' "$file"
            awk '$2 ~ /^SHA256:/ {print "    "$2"  "$NF}' <<< "$prints"
            ((count+=1))
        fi
    done
    ((count)) || echo 'В настроенных файлах пользователя читаемые ключи не найдены.'
    heading 'Политика сервера для новых соединений'
    action_rows '1  Разрешить пароль или ключ' '2  Только публичный ключ'
    local mode password methods
    ask_action mode || return 0
    case $mode in
        '') return 0;;
        1) password=yes; methods=any;;
        2) password=no; methods=publickey
           if (( count == 0 )) && grep -Fxq 'authorizedkeyscommand none' <<< "$cfg" &&
               grep -Fxq 'trustedusercakeys none' <<< "$cfg"; then
               warn 'Сначала добавьте ключ для выбранного пользователя.'; return 1
           fi
           echo "До применения проверьте вход по ключу для $account в отдельной SSH-сессии."
           yes || return 0;;
        *) return 1;;
    esac
    echo "Будут установлены PasswordAuthentication $password и AuthenticationMethods $methods."
    echo 'Интерактивная аутентификация PAM (включая OTP этим способом) будет выключена.'
    echo 'Изменение действует глобально. Блоки Match и ограничения root могут задавать исключения.'
    echo 'После применения откройте новое SSH-соединение. Без подтверждения настройки будут возвращены.'
    yes || return 0
    local target=/etc/ssh/sshd_config.d/00-leo-access.conf backup timer
    /usr/sbin/sshd -t || return 1
    history_start "Режим $methods для новых SSH-соединений" || return 1
    backup=$(mktemp -d /run/leo-ssh.XXXXXXXX) || return 1
    timer="leo-ssh-rollback-${backup##*.}"
    if [[ -e $target ]]; then cp -p "$target" "$backup/original" || return 1; fi
    cat > "$backup/rollback" <<'ROLLBACK' || return 1
#!/bin/bash
set -e
cd "$(dirname "$0")"
target=/etc/ssh/sshd_config.d/00-leo-access.conf
exec 8>lock
flock 8
[[ -f armed ]] || exit 0
if [[ -f original ]]; then cp -p original "$target"; else rm -f "$target"; fi
/usr/sbin/sshd -t && systemctl reload ssh.service
rm -f armed
ROLLBACK
    touch "$backup/armed" || return 1
    systemd-run --quiet --unit="$timer" --on-active=3min /bin/bash "$backup/rollback" || return 1
    trap 'bash "$backup/rollback"' EXIT
    printf 'PasswordAuthentication %s\nPubkeyAuthentication yes\nKbdInteractiveAuthentication no\nAuthenticationMethods %s\n' "$password" "$methods" > "$backup/new" &&
        install -m 644 "$backup/new" "$target" && /usr/sbin/sshd -t || return 1
    cfg=$(/usr/sbin/sshd -T -C "$context") || return 1
    local option
    for option in "passwordauthentication $password" "authenticationmethods $methods" "pubkeyauthentication yes" "kbdinteractiveauthentication no"; do
        grep -Fxq "$option" <<< "$cfg" || { warn 'Другая директива SSH имеет приоритет. Возвращаю настройки.'; return 1; }
    done
    systemctl reload ssh.service || return 1
    printf '\n%s❯ Проверьте новый вход. Сохранить настройки? (y/n) (120 секунд) %s' "$action_color" "$reset" >&2
    local answer
    if read -r -t 120 answer && [[ $answer == [yY] ]]; then
        (flock -x 8 && test -f "$backup/armed" && rm "$backup/armed") 8>"$backup/lock" || return 1
    else
        bash "$backup/rollback" || return 1
        echo 'Восстановлены предыдущие настройки.'
    fi
    trap - EXIT
    systemctl stop "$timer.timer" || return 1
    rm -f "$backup"/{rollback,lock,original,new} && rmdir "$backup"
)

server_dashboard() {
    local dns containers services packages virt choice_dashboard
    heading "$(server_name)  ·  ${PRETTY_NAME:-Ubuntu}"
    printf '  %s  ·  %s  ·  %s\n' "$(uname -r)" "$(uname -m)" "$(date '+%F %R %Z')"
    virt=$(systemd-detect-virt 2>/dev/null)
    printf '  Среда: %s  ·  Доступно CPU: %s\n' "${virt:-неизвестно}" "$(nproc)"
    awk '{printf "  Время работы: %d д %d ч %d мин\n", $1/86400, ($1%86400)/3600, ($1%3600)/60}' /proc/uptime
    awk '{printf "  Нагрузка за 1 / 5 / 15 мин: %s / %s / %s\n",$1,$2,$3}' /proc/loadavg
    health_report || warn 'Сводка состояния неполная.'
    heading 'Ресурсы'
    awk '/^MemTotal:/ {total=$2} /^MemAvailable:/ {avail=$2}
         END {if(total) printf "  RAM       %.1f / %.1f ГиБ занято  ·  %.1f ГиБ доступно\n",(total-avail)/1048576,total/1048576,avail/1048576}' /proc/meminfo
    df -h --output=target,used,size,avail,pcent -x tmpfs -x devtmpfs -x squashfs |
        awk 'NR>1 {printf "  %-8s  %s / %s занято (%s)  ·  %s свободно\n",$1,$2,$3,$5,$4}'
    swap_status
    local available_bytes suggestion
    if available_bytes=$(swap_space) && suggestion=$(swap_recommendation "$available_bytes"); then
        swap_advice "$suggestion"
    fi
    heading 'Сеть и DNS'
    ip -brief address show scope global | awk '{$2=""; print "  "$0}'
    ip -4 route show default | sed 's/^/  IPv4  /'
    ip -6 route show default | sed 's/^/  IPv6  /'
    dns=$(resolvectl dns 2>/dev/null | awk -F ": " 'NF>1 && length($2) {print "  DNS  "$0}')
    if [[ -z $dns && -r /etc/resolv.conf ]]; then
        dns=$(awk '$1=="nameserver"{print "  DNS  "$2"  (/etc/resolv.conf)"}' /etc/resolv.conf)
    fi
    printf '%s\n' "${dns:-  DNS-серверы не определены.}"
    heading 'Пользователи с оболочкой'
    login_users
    heading 'Работающие службы'
    if services=$(systemctl list-units --type=service --state=running --no-legend --no-pager --plain); then
        printf '%s\n' "$services" | awk 'NF {sub(/\.service$/,"",$1); printf "  %s\n",$1}' | paste - - - | expand -t 24
    else
        warn 'Список служб недоступен.'
    fi
    heading 'Docker · контейнеры'
    if ! command -v docker >/dev/null; then
        echo '  Docker CLI не установлен.'
    elif containers=$(timeout 5 docker --host unix:///var/run/docker.sock ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null); then
        if [[ -z $containers ]]; then echo '  Контейнеров нет.'; else
            printf '%s\n' "$containers" | awk -F '\t' '{printf "  %s  ·  %s\n    %s\n",$1,$3,$2}'
        fi
    else
        warn 'Локальный Docker Engine недоступен.'
    fi
    heading 'Установленные программы · пакеты dpkg'
    packages=$(dpkg-query -W -f='${db:Status-Status}\t${binary:Package}\t${Version}\n' |
        awk -F '\t' '$1=="installed" {print $2 "\t" $3}') || return 1
    printf '  Всего пакетов: %s\n' "$(printf '%s\n' "$packages" | awk 'NF{n++} END{print n+0}')"
    printf '%s\n' "$packages" | awk -F '\t' '
        $1 ~ /^(nginx|apache2|caddy|haproxy|traefik|postgresql(-[0-9]+)?|mysql-server|mariadb-server|redis-server|valkey-server|docker.io|docker-ce|containerd.io|bind9|unbound|dnsmasq|openssh-server|wireguard-tools|postfix|dovecot-core|rinetd|ufw)$/ {
            printf "  %-20s %s\n",$1,$2
        }'
    action_rows '1  Все пакеты и версии'
    ask_action choice_dashboard || return 0
    if [[ $choice_dashboard == 1 || $choice_dashboard == [pP] ]]; then
        if command -v less >/dev/null; then LESSSECURE=1 less -FX <<< "$packages"; else printf '%s\n' "$packages"; fi
    fi
}

menu_help() {
    case $1 in
        0) heading '0 · Выход'
            echo 'Закрывает меню и возвращает в оболочку. То же делает q. Службы и таймеры продолжают работать после выхода из SSH.' ;;
        4) heading '4 · Проброс портов'
            echo 'При открытии LEO принимает одиночные правила TCP/UDP DNAT из IPv4 PREROUTING и включает автозапуск.'
            echo 'Добавление запрашивает входной порт, протокол и адрес назначения. Для удаления выберите номер строки.'
            echo 'Подробный просмотр показывает соединения и сторонние правила, включая Docker и nftables.' ;;
        9) heading '9 · Автообновления безопасности'
            cat <<'HELP'
LEO при необходимости устанавливает unattended-upgrades и создаёт файл настроек APT
/etc/apt/apt.conf.d/99leo-security. Он задаёт ежедневную проверку списков пакетов
и установку обновлений из каналов безопасности Ubuntu, включая доступные каналы ESM.
LEO включает таймеры apt-daily и apt-daily-upgrade. Можно сразу обновить пакеты текущего выпуска Ubuntu.
HELP
            ;;
        2) heading '2 · Диски и очистка'
            cat <<'HELP'
Сначала LEO показывает занятое и свободное место, размеры кэша APT и журналов,
затем список пакетов, которые APT предлагает удалить, включая устаревшие ядра.
Для поиска крупных каталогов выберите 1, для очистки — 2. Ответ y очищает кэш APT и сокращает архивы journald
до 64 МБ. Удаление перечисленных пакетов подтверждается отдельно.
Очистка журналов сокращает историю SSH. Постоянные лимиты задаёт пункт 10.
HELP
            ;;
        10) heading '10 · Ограничить размер журналов'
            cat <<'HELP'
После подтверждения LEO записывает /etc/systemd/journald.conf.d/99-leo.conf.
Лимиты journald составляют 64 МБ на диске, 16 МБ в памяти и до 7 дней хранения.
LEO перезапускает journald, переключает журнал и сразу очищает архивы по возрасту и размеру.
Настройки сохраняются после перезагрузки. Глубина истории SSH в пункте 8 может сократиться.
HELP
            ;;
        8) heading '8 · Попытки входа по SSH'
            cat <<'HELP'
LEO читает сохранившиеся записи OpenSSH в systemd-journal за последние 30 дней.
События Accepted и Failed дают число успешных и отклонённых попыток. Меню также показывает
дату первой доступной записи SSH за период. По запросу выводит время, результат, пользователя,
IP и метод входа для каждой попытки. В просмотрщике less листайте стрелками и нажмите q для выхода.
После очистки или ротации журналов отчёт охватывает только сохранившиеся записи.
HELP
            ;;
        1) heading '1 · Обзор сервера'
            printf '%s\n' 'Снимок на момент открытия: система, ресурсы, сеть, DNS и службы systemd.' \
                'Для локального Docker показаны имена, образы и состояния всех контейнеров.' \
                'Введите 1 для просмотра пакетов dpkg с версиями. В less клавиша / ищет, q закрывает список.'
            ;;
        3) heading '3 · Swap'
            printf '%s\n' 'Показывает общий объём подкачки, использование и активные файлы или разделы.' \
                'Можно добавить отдельный swap-файл LEO в /var/lib/leo. Enter принимает рекомендованный размер в ГиБ.' \
                'Базовая цель по RAM: до 2 ГиБ — 2 ГиБ swap, до 8 — 4 ГиБ, выше — 8 ГиБ.' \
                'LEO вычитает активную подкачку и оставляет минимум 1 ГиБ свободного места.' \
                'После подтверждения LEO выделяет место, включает подкачку и автозапуск через systemd.' ;;
        7) heading '7 · Пользователи и SSH'
            echo 'Список учётных записей с оболочкой, эффективные параметры SSH и отпечатки ключей выбранного пользователя.'
            echo 'Смена режима действует на сервер. Проверьте вход во второй сессии и подтвердите сохранение.' ;;
        5) heading '5 · Фаервол и порты'
            echo 'Показывает число TCP-соединений на локальный порт (суммарно по адресам), потоки DNAT по conntrack, процессы, публикации Docker, пробросы и действующие правила UFW.'
            echo 'Разрешение добавляется в конец, блокировка — в начало. Оба действия касаются входящего трафика.'
            echo 'Для снятия выберите номер отдельной строки UFW, включая ранее созданные входящие правила. SSH и обнаруженные пробросы защищены.' ;;
        6) heading '6 · DNS и шифрование'
            echo 'Показывает DNS и домены маршрутизации для каждого интерфейса. Google и резерв Cloudflare используют исходящий TCP 853.'
            echo 'LEO сохраняет глобальную настройку systemd-resolved, проверяет запрос без кэша и при ошибке возвращает прежнюю конфигурацию.'
            echo 'Действие 2 удаляет только файл LEO. VPN и отдельные домены могут применять свои параметры DNS.' ;;
        11) heading '11 · История и откат'
            echo 'Выберите запись SSH, DNS, UFW или пробросов. LEO сверит текущие настройки со снимком перед откатом.' ;;
    esac
}
check_version() {
    local latest
    printf 'LEO %s · проверяю версию…\n' "$LEO_VERSION"
    latest=$(curl -fsS --connect-timeout 3 --max-time 8 \
        -H 'Accept: application/vnd.github.raw+json' \
        "https://api.github.com/repos/arkatov/leo/contents/leo.sh?ref=main&t=$(date +%s)-$RANDOM" |
        sed -nE 's/^readonly LEO_VERSION=([0-9]+\.[0-9]+\.[0-9]+)$/\1/p') || latest=''
    if [[ ! $latest =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        warn "Версию на GitHub проверить не удалось. Запущена $LEO_VERSION."
    elif [[ $latest == "$LEO_VERSION" ]]; then
        printf '%sВерсия актуальна.%s\n' "$green" "$reset"
    else
        warn "Версия на GitHub: $latest. Запущена: $LEO_VERSION."
        echo 'Для обновления выйдите из меню и выполните:'
        echo 'curl -fsSL https://github.com/arkatov/leo/releases/latest/download/leo.sh | sudo bash'
    fi
}
menu_section() {
    printf '\n%s%s%s\n' "$title_color" "$1" "$reset"
    shift
    action_rows "$@"
}
main() {
    [[ $EUID == 0 ]] || { warn 'Запустите через sudo.'; return 1; }
    source /etc/os-release || return 1
    case "$ID/$VERSION_ID" in ubuntu/24.*|ubuntu/26.*) ;; *) warn 'Требуется Ubuntu 24.x или 26.x.'; return 1;; esac
    command -v ss >/dev/null || package iproute2 || return 1
    command -v flock >/dev/null || package util-linux || return 1
    exec 9>/run/leo-menu.lock || return 1
    flock -n 9 || { warn 'Меню уже открыто в другой сессии.'; return 1; }
    check_version
    local choice host
    host=$(server_name)
    while true; do
        heading "LEO $LEO_VERSION  ·  Ubuntu $VERSION_ID  ·  $host"
        menu_section 'Система' ' 1  Обзор сервера' ' 2  Диски и очистка' ' 3  Подкачка (Swap)'
        menu_section 'Сеть' ' 4  Проброс портов' ' 5  Фаервол и соединения' ' 6  DNS и шифрование'
        menu_section 'Доступ и безопасность' ' 7  Пользователи и настройки SSH' ' 8  История входов SSH' ' 9  Автообновления безопасности'
        menu_section 'Обслуживание' '10  Лимиты журналов' '11  История и откат'
        printf '\n  %s 0 или q%s  Выход     ·     Справка: номер и ?, например 1?\n' "$white" "$reset"
        ask_action choice || return 0
        case $choice in
            [0-9]\?|1[01]\?) menu_help "${choice%?}"; ask 'Enter — вернуться в меню' choice; continue;;
            1) server_dashboard;; 2) clean_disk;; 3) swap_menu;;
            4) ports_menu;; 5) tracked UFW firewall_menu;; 6) tracked DNS dns_menu;;
            7) tracked SSH ssh_access;; 8) ssh_history;; 9) updates;;
            10) limit_logs;; 11) history_menu;; 0|q) return 0;;
            *) warn 'Введите номер из меню.'; continue;;
        esac
        if (( $? )); then warn 'Не удалось завершить действие. Подробности выше.'
        fi
    done
}
if [[ ${BASH_SOURCE[0]:-} == "$0" || -z ${BASH_SOURCE[0]:-} ]]; then main </dev/tty; fi
