#!/usr/bin/env bash
# Run without root. Exercise the actual import, prompts and menu with fake OS tools.
set -eu
source "$(dirname "$0")/../leo.sh"
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cat > "$dir/rules" <<'RULES'
-A PREROUTING -p udp --dport 443 -j DNAT --to-destination 192.0.2.2:47741
-A PREROUTING -p tcp --dport 222 -j DNAT --to-destination 192.0.2.2:22
RULES
iptables() { cat "$dir/rules"; }
history_start() { :; }
tracked() { shift; "$@"; }
prepare_nat() { :; }
systemctl() { return 0; }
ufw() { [[ $1 == status ]] && echo 'Status: active'; }
run_menu() {
    ports_menu
    echo 'RETURNED TO MAIN MENU'
}
out=$(run_menu 2>&1 <<'ANSWERS'
n
n

ANSWERS
)
[[ $out == *'RETURNED TO MAIN MENU'* && $out == *'222/tcp → 192.0.2.2:22'* && $out == *'443/udp → 192.0.2.2:47741'* ]]
[[ $out != *'Введите y или n'* ]]
