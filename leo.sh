#!/usr/bin/env bash
set -uo pipefail
export LC_ALL=C
readonly LEO_VERSION=1.7.3
dir=/etc/leo/ports
unit=/etc/systemd/system/leo-port@.service
action_color='' title_color='' green='' yellow='' reset=''
if [[ -t 1 && ${TERM:-dumb} != dumb && -z ${NO_COLOR+x} ]]; then
    action_color=$'\033[1;96m' title_color=$'\033[1;92m' green=$'\033[1;32m' yellow=$'\033[1;33m' reset=$'\033[0m'
fi
heading() { printf '\n%s◆ %s%s\n' "$title_color" "$1" "$reset"; }
warn() { printf '%s%s%s\n' "$yellow" "$*" "$reset" >&2; }
ask() {
    printf '\n%s❯ %s%s ' "$action_color" "$1" "$reset" >&2
    read -r "$2" || exit 0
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
    printf 'Разрешить %s/%s в UFW для %s? При выключенном UFW правило сохранится.\n' "$ruleport" "$p" "${ip:-$bind}"
    yes || return 0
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
    ask 'Протокол [1 TCP / 2 UDP / 3 оба]:' proto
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
    trap - EXIT INT TERM
    for p in "${protocols[@]}"; do offer_ufw "$port-$p" "$p" "$port" || return 1; done
)
ports_menu() {
    local file id target choice selected
    local -a ids labels
    sync_ports || warn 'Импорт завершён не полностью. Доступны сохранённые пробросы и просмотр правил.'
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
            printf '  [%d]  %s\n' "${#ids[@]}" "${labels[${#labels[@]}-1]}"
        done
        (( ${#ids[@]} )) || echo '  Управляемых пробросов нет.'
        printf '\n  1  Добавить проброс\n  2  Удалить по номеру\n  3  Все правила и соединения\n'
        ask 'Действие (Enter — назад)' choice
        case $choice in
            '') return 0;;
            1) add_ports || warn 'Добавление не завершено.';;
            2) (( ${#ids[@]} )) || continue
               ask 'Номер проброса для удаления (Enter — назад):' selected
               [[ -n $selected ]] || continue
               if [[ ! $selected =~ ^[1-9][0-9]{0,5}$ ]] || (( selected > ${#ids[@]} )); then
                   warn 'Выберите номер из списка.'; continue
               fi
               echo "Удалить ${labels[selected-1]} и отключить автозапуск?"
               if yes; then delete_port "${ids[selected-1]}" || return 1; fi;;
            3) list_ports || return 1;;
            *) warn 'Введите номер действия.';;
        esac
    done
}
delete_port() {
    local id=$1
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
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
}
clean_disk() {
    heading 'Диски · всего / занято / свободно'
    df -h -x tmpfs -x devtmpfs -x squashfs || return 1
    heading 'Что можно очистить'
    echo 'Кэш APT и архивы журнала systemd. Для сравнения показан полный размер /var/log.'
    journalctl --disk-usage && du -sh /var/log /var/cache/apt/archives || return 1
    heading 'Пакеты для автоудаления, включая устаревшие ядра'
    apt-get -s autoremove || return 1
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
firewall_menu() {
    port_activity || return 1
    if command -v docker >/dev/null; then
        heading 'Docker · контейнер и порты'
        timeout 5 docker --host unix:///var/run/docker.sock ps --format '  {{.Names}}  {{.Ports}}' || warn 'Docker недоступен.'
    fi
    list_managed_ports
    if command -v iptables >/dev/null; then show_iptables || return 1; fi
    heading 'UFW · входящие соединения и пересылка'
    command -v ufw >/dev/null || { echo 'UFW не установлен.'; return 0; }
    local status mode port proto snapshot ids id marker
    status=$(ufw status numbered) || return 1
    printf '%s\n' "$status"
    [[ $status == 'Status: active'* ]] || { echo 'UFW выключен.'; return 0; }
    ask '1 — разрешить, 2 — блокировать, 3 — снять правило по номеру, Enter — назад:' mode
    case $mode in '') return 0;; 1|2|3) ;; *) return 1;; esac
    local selected row rule_pattern
    if [[ $mode == 3 ]]; then
        ask 'Номер строки UFW для удаления (Enter — назад):' selected
    else
        ask 'Номер строки UFW или новый порт/протокол (Enter — назад):' selected
    fi
    [[ -n $selected ]] || return 0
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
    if ! command -v resolvectl >/dev/null || ! systemctl is-active --quiet "$service"; then
        warn 'systemd-resolved недоступен. Текущие DNS-серверы:'
        awk '$1=="nameserver"{print "  "$2}' /etc/resolv.conf
        return
    fi
    resolvectl --no-pager status || return 1
    printf '\n  1  Включить DoT · Google + резерв Cloudflare\n  2  Убрать настройку LEO\n'
    ask 'Выберите действие (Enter — назад):' mode
    case $mode in '') return 0;; 1|2) ;; *) return 1;; esac
    if [[ -L $file || ( -e $file && ! -f $file ) ]] ||
       { [[ -f $file ]] && ! grep -Fxq "$marker" "$file"; }; then
        warn "Путь $file занят сторонней конфигурацией."; return 1
    fi
    if [[ $mode == 1 ]]; then
        if ! awk '$1=="nameserver" {n++; if($2!="127.0.0.53" && $2!="127.0.0.54") other++}
                   END {exit !(n && !other)}' /etc/resolv.conf; then
            warn 'В /etc/resolv.conf используется другой DNS. Сначала настройте системный stub systemd-resolved.'; return 1
        fi
        echo 'Основной DNS: 8.8.8.8 и 8.8.4.4, TLS с проверкой dns.google, исходящий TCP 853.'
        echo 'Резерв Cloudflare: 1.1.1.1 и 1.0.0.1, TLS с проверкой one.one.one.one.'
        echo 'Домены VPN и DNS с отдельной маршрутизацией могут использовать настройки интерфейса.'
    else
        [[ -f $file ]] || { echo 'Настройка LEO отсутствует.'; return 0; }
        echo 'Удалить настройку LEO и применить остальные параметры systemd-resolved?'
    fi
    yes || return 0
    install -d "$folder" || return 1
    tmp=$(mktemp -d "$folder/.leo-dot.XXXXXXXX") || return 1
    local changed=0
    finish_dns() {
        if (( changed )); then
            warn 'Восстанавливаю предыдущую конфигурацию DNS.'
            if [[ -f $tmp/previous ]]; then mv -f "$tmp/previous" "$file"; else rm -f "$file"; fi &&
                systemctl restart "$service" || { warn "Ошибка отката. Проверьте $file и $tmp."; return 1; }
        fi
        rm -f "$tmp/new" "$tmp/previous" && rmdir "$tmp"
    }
    trap finish_dns EXIT
    trap 'exit 1' INT TERM HUP
    if [[ -f $file ]]; then cp -p "$file" "$tmp/previous" || return 1; fi
    if [[ $mode == 1 ]]; then
        printf '%s\n' "$marker" '[Resolve]' 'DNS=' "DNS=$servers" \
            'FallbackDNS=' 'Domains=~.' 'DNSOverTLS=yes' > "$tmp/new" || return 1
        chmod 644 "$tmp/new" || return 1
        changed=1
        mv -f "$tmp/new" "$file" || return 1
    else
        changed=1
        rm "$file" || return 1
    fi
    systemctl restart "$service" || return 1
    if [[ $mode == 1 ]]; then
        global=$(resolvectl --no-pager status | awk '/^Link [0-9]+/{links=1} !links') || return 1
        [[ $global == *'+DNSOverTLS'* && $global == *'~.'* ]] ||
            { warn 'Активные глобальные настройки отличаются от выбранных.'; return 1; }
        for endpoint in $servers; do
            [[ $global == *"$endpoint"* ]] || { warn "DNS-сервер $endpoint отсутствует."; return 1; }
        done
    fi
    timeout 12 resolvectl --cache=no --protocol=dns query example.org || return 1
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
            ask "Размер в ГиБ [Enter — $recommended, 0 — назад]:" size
            size=${size:-$recommended}
        else
            ask 'Дополнительный размер в ГиБ (Enter — назад):' size
        fi
        [[ -n $size && $size != 0 ]] || return 0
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
    ask 'Имя пользователя, * — все учётные записи, Enter — назад:' account
    if [[ $account == '*' ]]; then
        getent passwd | awk -F: '{print $1 "  ·  UID " $3 "  ·  " $7}'
        ask 'Имя пользователя для просмотра ключей (Enter — назад):' account
    fi
    [[ -n $account ]] || return 0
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
    printf '%s\n' 'Политика сервера для новых соединений:' '  1  Разрешить пароль или ключ' '  2  Только публичный ключ' '  Enter  Назад'
    local mode password methods
    ask 'Выберите режим' mode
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
    ask 'Все пакеты и версии — P, вернуться в меню — Enter' choice_dashboard
    if [[ $choice_dashboard == [pP] ]]; then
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
LEO включает таймеры apt-daily и apt-daily-upgrade. Установку выполняет APT по расписанию.
HELP
            ;;
        2) heading '2 · Диски и кандидаты на очистку'
            cat <<'HELP'
Показывает общий, занятый и свободный объём по файловым системам, размер журнала systemd,
каталога /var/log и кэша APT. Размер журнала на диске может входить в размер /var/log.
Затем LEO запускает симуляцию apt-get autoremove. Вы увидите зависимости и старые ядра,
которые APT считает ненужными. После обзора нажмите y для очистки кэша и архивов или n для выхода. Удаление пакетов подтверждается отдельно.
HELP
            ;;
        10) heading '10 · Очистить диск'
            cat <<'HELP'
Сначала LEO показывает отчёт из пункта 2 и список пакетов для автоудаления.
Первое подтверждение очищает кэш скачанных пакетов APT, переключает активный журнал
и удаляет старые архивы journald до целевого размера 64 МБ. Активный журнал занимает дополнительное место.
Второе подтверждение запускает apt-get autoremove для ненужных зависимостей, включая старые ядра,
если их выбрал APT. Можно выполнить первую очистку и на вопрос об удалении пакетов ответить n.
Удалённые записи исчезнут и из истории SSH. Постоянные лимиты задаёт пункт 11.
HELP
            ;;
        11) heading '11 · Ограничить размер журналов'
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
                'Введите P для просмотра пакетов dpkg с версиями. В less клавиша / ищет, q закрывает список.'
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
    printf '  %s\n' "$@"
}
main() {
    [[ $EUID == 0 ]] || { warn 'Запустите через sudo.'; return 1; }
    source /etc/os-release || return 1
    case "$ID/$VERSION_ID" in ubuntu/24.*|ubuntu/26.*) ;; *) warn 'Требуется Ubuntu 24.x или 26.x.'; return 1;; esac
    exec 9>/run/leo-menu.lock || return 1
    flock -n 9 || { warn 'Меню уже открыто в другой сессии.'; return 1; }
    check_version
    local choice host
    host=$(server_name)
    while true; do
        heading "LEO $LEO_VERSION  ·  Ubuntu $VERSION_ID  ·  $host"
        menu_section 'Система' ' 1  Обзор сервера' ' 2  Диски и свободное место' ' 3  Подкачка (Swap)'
        menu_section 'Сеть' ' 4  Проброс портов' ' 5  Фаервол и соединения' ' 6  DNS и шифрование'
        menu_section 'Доступ и безопасность' ' 7  Пользователи и настройки SSH' ' 8  История входов SSH' ' 9  Автообновления безопасности'
        menu_section 'Обслуживание' '10  Очистка диска' '11  Лимиты журналов'
        printf '\n   0 или q  Выход     ·     Справка: номер и ?, например 1?\n'
        ask 'Выберите действие' choice
        case $choice in
            [0-9]\?|1[01]\?) menu_help "${choice%?}"; ask 'Enter — вернуться в меню' choice; continue;;
            1) server_dashboard;; 2) clean_disk;; 3) swap_menu;;
            4) ports_menu;; 5) firewall_menu;; 6) dns_menu;;
            7) ssh_access;; 8) ssh_history;; 9) updates;;
            10) clean_disk;; 11) limit_logs;; 0|q) return 0;;
            *) warn 'Введите номер из меню.'; continue;;
        esac
        if (( $? )); then warn 'Не удалось завершить действие. Подробности выше.'
        fi
    done
}
if [[ ${BASH_SOURCE[0]:-} == "$0" || -z ${BASH_SOURCE[0]:-} ]]; then main </dev/tty; fi
