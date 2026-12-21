#!/bin/sh
# shellcheck disable=SC2154
# SPDX-License-Identifier: Unlicense
# /usr/lib/wlan1-dhcp.sh -- обработчик событий udhcpc для wlan1 (запускается как udhcpc -s).
# Ставит адрес, маршруты в отдельную таблицу и правила "трафик 3proxy -> таблица wlan1", кладёт DNS сети в /var/run/wlan1.dns.
IF=wlan1; TBL=100; PREF=100; PX_UID=10800
RUN=/var/run
clear_rules() { while ip rule del pref $PREF 2>/dev/null; do :; done; }
case "$1" in
  deconfig)
    clear_rules
    ip route flush table $TBL 2>/dev/null
    ip -4 addr flush dev $IF 2>/dev/null
    rm -f $RUN/wlan1.dns ;;
  bound|renew)
    MASK=${mask:-24}
    if ! ip -4 addr show dev $IF | grep -q "inet $ip/$MASK "; then
        ip -4 addr flush dev $IF
        ip addr add "$ip/$MASK" dev $IF noprefixroute
    fi
    ip route flush table $TBL 2>/dev/null
    NETWORK=""
    eval "$(ipcalc.sh "$ip/$MASK" 2>/dev/null)"
    [ -n "$NETWORK" ] && ip route add "$NETWORK/$MASK" dev $IF src "$ip" table $TBL
    GW="${router%% *}"
    [ -n "$GW" ] && ip route add default via "$GW" dev $IF onlink table $TBL
    clear_rules
    ip rule add pref $PREF from "$ip" lookup $TBL
    ip rule add pref $PREF uidrange $PX_UID-$PX_UID lookup $TBL
    echo "$dns" > $RUN/wlan1.dns
    rm -f $RUN/wlan1.static ;;   # настоящий адрес от DHCP заменил заданный вручную
esac
exit 0
