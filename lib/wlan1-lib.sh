# shellcheck shell=sh disable=SC2154,SC2034,SC1090
# SPDX-License-Identifier: Unlicense
# /usr/lib/wlan1-lib.sh -- расширение для /usr/bin/wlan1:
# доверенные сети (trust), журнал подключений, файлы статуса сетей, имена из names.txt.
# Подключается из /usr/bin/wlan1 перед разбором команд и переопределяет одноимённые функции.

# ---------- настройки ----------
LIB_VERSION="1.1.1"                                # версия набора (должна совпадать с VERSION в wlan1)
SYNC_DIR=/root/syncthing/Zametki_ALL/Other/OWRT   # папка Syncthing: статусы сетей, names.txt, logs/, OldLogs/
LOG_DIR=$SYNC_DIR/logs
ARCHIVE_FILE=$SYNC_DIR/scan-archive.txt           # архив сканов: сигнал, канал, ширина, время; время последнего подключения
MISS_LIST=/tmp/wlan1-missing.list
OLD_LOG_DIR=$SYNC_DIR/OldLogs
HOSTS_FILE=$SYNC_DIR/names.txt                    # случайные имена для недоверенных сетей, одно в строке
SETTLE_SECS=15                                    # через сколько секунд уточнить сигнал и скорость
MIN_VALID_TIME=1735689600                         # 2025-01-01: часы до этой даты считаем несинхронизированными
SESSION=$RUN/wlan1.session
TRUST_FLAG=$RUN/wlan1.trust
SETTLE_PID=$RUN/wlan1.settle.pid
ADAPTER_FILE=$RUN/wlan1.adapter

# ---------- помощники ----------
now()       { date '+%Y-%m-%d %H:%M:%S'; }
router_id() { printf '%s' "$(cat /proc/sys/kernel/hostname 2>/dev/null)" | tr -c 'A-Za-z0-9._-' '_'; }
bytes()     { cat "/sys/class/net/$IF/statistics/$1" 2>/dev/null || echo 0; }
sta_val()   { iw dev "$IF" station dump 2>/dev/null | sed -n "s/^[[:space:]]*$1:[[:space:]]*//p" | head -n 1; }
wsubnet()   { ip route show table "$TBL" 2>/dev/null | awk '$1 ~ /\// {print $1; exit}'; }
profile_is_open() { grep -q 'key_mgmt=NONE' "$DIR/$1.conf" 2>/dev/null; }
sess_set()  { sed -i "/^$1=/d" "$SESSION" 2>/dev/null; printf "%s='%s'\n" "$1" "$2" >> "$SESSION"; }

adapter_id() {   # драйвер-VIDPID, например rt2800usb-148f3070
    d=$(basename "$(readlink /sys/class/net/$IF/device/driver 2>/dev/null)" 2>/dev/null)
    v=$(cat /sys/class/net/$IF/device/../idVendor 2>/dev/null)
    p=$(cat /sys/class/net/$IF/device/../idProduct 2>/dev/null)
    [ -n "$d" ] && [ "$d" != "." ] || d=$IF
    echo "$d${v:+-$v$p}"
}

# ---------- журнал ----------
log_file() { echo "$LOG_DIR/wlan1-owrt-$(router_id)-${1:-$(adapter_id)}.log"; }

log_rotate() {   # прошлый месяц уходит в OldLogs/...-YYYY.MM.log
    [ -f "$1" ] || return 0
    [ "$(date +%s)" -gt "$MIN_VALID_TIME" ] || return 0
    fm=$(stat -c %y "$1" 2>/dev/null | cut -c1-7 | tr '-' '.')
    [ -n "$fm" ] && [ "$fm" != "$(date +%Y.%m)" ] || return 0
    mkdir -p "$OLD_LOG_DIR" 2>/dev/null || return 0
    cat "$1" >> "$OLD_LOG_DIR/$(basename "$1" .log)-$fm.log" && rm -f "$1"
}

log_sep() {   # пустая строка перед новым блоком; оборванную строку (отключили свет) сначала закрываем
    [ -s "$1" ] || return 0
    if [ "$(tail -c 1 "$1" | wc -l)" -eq 0 ]; then printf '\n\n' >> "$1"
    elif [ -n "$(tail -n 1 "$1")" ]; then printf '\n' >> "$1"
    fi
}

wlog() {
    a=$(cat "$ADAPTER_FILE" 2>/dev/null); [ -n "$a" ] || a=$(adapter_id)
    ts=$(now); [ "$(date +%s)" -gt "$MIN_VALID_TIME" ] || ts="$ts (часы не синхронизированы)"
    logger -t wlan1-log "$*"
    mkdir -p "$LOG_DIR" 2>/dev/null || return 0
    f=$(log_file "$a"); log_rotate "$f"
    case "$*" in
        "ON "*) log_sep "$f" ;;
        *) [ -f "$SESSION" ] || log_sep "$f" ;;
    esac
    printf '%s  %s\n' "$ts" "$*" >> "$f" 2>/dev/null
    ( sync ) >/dev/null 2>&1 &
    return 0
}

cur_profile() {   # профиль, с которым wlan1 подключён сейчас (пусто, если не подключён)
    [ -f "$SESSION" ] && alive "$WPA_PID" && connected || return 0
    sed -n "s/^S_PROFILE='\(.*\)'$/\1/p" "$SESSION"
}

cmd_log() {
    f=$(log_file "$(cat "$ADAPTER_FILE" 2>/dev/null)")
    [ -f "$f" ] || { echo "журнала этого адаптера ещё нет; файлы в $LOG_DIR:"; ls -1 "$LOG_DIR" 2>/dev/null; return 0; }
    tail -n "${1:-30}" "$f"
}

# ---------- доверие и файлы статуса ----------
trust_raw() {   # профиль -> yes | no | conflict | nodir
    [ -d "$SYNC_DIR" ] || { echo nodir; return; }
    t=0; f=0
    [ -f "$SYNC_DIR/$1-trusted.txt" ] && t=1
    [ -f "$SYNC_DIR/$1-not_trusted.txt" ] && f=1
    if [ $t = 1 ] && [ $f = 1 ]; then echo conflict
    elif [ $t = 1 ]; then echo yes
    else echo no; fi
}

is_trusted() { [ "$(trust_raw "$1")" = yes ] && ! profile_is_open "$1"; }

net_trust_file() {   # путь к файлу статуса сети (при конфликте и отсутствии -- not_trusted)
    if [ "$(trust_raw "$1")" = yes ]; then echo "$SYNC_DIR/$1-trusted.txt"
    else echo "$SYNC_DIR/$1-not_trusted.txt"; fi
}

net_status_init() {
    mkdir -p "$SYNC_DIR" 2>/dev/null || return 0
    if [ ! -f "$SYNC_DIR/$1-trusted.txt" ] && [ ! -f "$SYNC_DIR/$1-not_trusted.txt" ]; then
        printf 'Сеть (профиль): %s\nСтатус: профиль сохранён, подключений ещё не было\n\nДоверие определяет имя файла: -trusted.txt или -not_trusted.txt (или команды wlan1 trust / untrust).\n' "$1" > "$SYNC_DIR/$1-not_trusted.txt"
    fi
    return 0
}

status_write() {   # $1 = профиль, $2 = итог сессии (необязательно)
    p="$1"; net_status_init "$p"; f=$(net_trust_file "$p")
    . "$SESSION" 2>/dev/null
    tmp=/tmp/wlan1-status.$$
    {
        echo "Сеть (профиль):         $p"
        echo "SSID:                   $(link_info | sed -n 's/^[[:space:]]*SSID: //p')"
        echo "Последнее подключение:  $S_STARTTXT"
        echo "BSSID точки:            $(link_info | sed -n 's/^Connected to \([^ ]*\).*/\1/p')"
        echo "Канал:                  $(iw dev "$IF" info 2>/dev/null | sed -n 's/^[[:space:]]*channel //p')"
        echo "Сигнал (средний):       $(sta_val 'signal avg')"
        echo "Скорость TX:            $(sta_val 'tx bitrate')"
        echo "Адаптер:                $S_ADAPTER"
        echo "IP / шлюз:              $(ifip "$IF") / $(ip route show table "$TBL" 2>/dev/null | awk '/^default/{print $3}')"
        echo "Личность в сети:        $S_IDENT"
        echo "Доверие в сессии:       $S_TRUST"
        [ -n "$2" ] && echo "Последняя сессия:       $2"
        echo
        echo "Сигнал и скорость уточняются через $SETTLE_SECS с после подключения и при отключении."
        echo "Доверие определяет имя файла: -trusted.txt или -not_trusted.txt (или wlan1 trust / untrust)."
    } > "$tmp"
    cat "$tmp" > "$f" 2>/dev/null; rm -f "$tmp"
}

cidr_overlap() {   # $1 $2 = a.b.c.d/N ; код 0, если подсети пересекаются
    awk -v a="$1" -v b="$2" '
    function n(s,   p) { split(s, p, "."); return ((p[1]*256 + p[2])*256 + p[3])*256 + p[4] }
    BEGIN {
        split(a, x, "/"); split(b, y, "/")
        m = (x[2]+0 < y[2]+0) ? x[2]+0 : y[2]+0
        d = 2 ^ (32 - m)
        exit (int(n(x[1]) / d) == int(n(y[1]) / d)) ? 0 : 1
    }'
}

trust_overlap() {   # код 0 = пересекается (или подсеть неизвестна), в OVERLAP -- пояснение
    ws=$(wsubnet); OVERLAP=""
    [ -n "$ws" ] || { OVERLAP="подсеть не определена"; return 0; }
    for d in $LISTEN_IFS; do
        o=$(ip -4 -o addr show dev "$d" 2>/dev/null | awk '{print $4; exit}')
        [ -n "$o" ] || continue
        if cidr_overlap "$ws" "$o"; then OVERLAP="$d $o"; return 0; fi
    done
    return 1
}

trust_rules_del() {
    while iptables -D INPUT -i "$IF" -j wlan1_trust 2>/dev/null; do :; done
    while iptables -D FORWARD -i "$IF" -j wlan1_trust_fwd 2>/dev/null; do :; done
    while iptables -t nat -D POSTROUTING -j wlan1_trust_nat 2>/dev/null; do :; done
    for c in wlan1_trust wlan1_trust_fwd; do iptables -F $c 2>/dev/null; iptables -X $c 2>/dev/null; done
    iptables -t nat -F wlan1_trust_nat 2>/dev/null; iptables -t nat -X wlan1_trust_nat 2>/dev/null
    rm -f "$TRUST_FLAG"
}

trust_rules_add() {   # свои цепочки: fw3 при перезагрузке стирает только свои
    s=$(wsubnet); [ -n "$s" ] || return 1
    trust_rules_del
    iptables -N wlan1_trust 2>/dev/null; iptables -N wlan1_trust_fwd 2>/dev/null
    iptables -t nat -N wlan1_trust_nat 2>/dev/null
    iptables -A wlan1_trust -s "$s" -j ACCEPT
    for d in $LISTEN_IFS; do
        iptables -A wlan1_trust_fwd -s "$s" -o "$d" -j ACCEPT
        iptables -t nat -A wlan1_trust_nat -s "$s" -o "$d" -j MASQUERADE
    done
    iptables -I INPUT 1 -i "$IF" -j wlan1_trust
    iptables -I FORWARD 1 -i "$IF" -j wlan1_trust_fwd
    iptables -t nat -I POSTROUTING 1 -j wlan1_trust_nat
    echo "$s" > "$TRUST_FLAG"
    return 0
}

trust_decide() {   # $1 = профиль; выставляет TRUST_TEXT и включает правила, если можно
    trust_rules_del
    TRUST_TEXT="not trusted: входящие закрыты"
    case "$(trust_raw "$1")" in
        nodir)    TRUST_TEXT="not trusted: папка $SYNC_DIR недоступна (безопасный режим)"; return 0 ;;
        conflict) TRUST_TEXT="not trusted: для $1 есть оба файла (-trusted и -not_trusted), исправь вручную"; return 0 ;;
        no)       return 0 ;;
    esac
    if profile_is_open "$1"; then TRUST_TEXT="not trusted: открытая сеть не может быть доверенной"; return 0; fi
    if trust_overlap; then TRUST_TEXT="not trusted: подсеть сети пересекается с локальной ($OVERLAP)"; return 0; fi
    if trust_rules_add; then TRUST_TEXT="TRUSTED: полный доступ к роутеру и локальной сети из подсети $(wsubnet)"
    else TRUST_TEXT="not trusted: не удалось включить правила файрвола"; fi
}

trust_state_text() {
    . "$SESSION" 2>/dev/null
    t="${S_TRUST:-не доверенная (входящие закрыты)}"
    if [ -f "$TRUST_FLAG" ] && ! iptables -C INPUT -i "$IF" -j wlan1_trust 2>/dev/null; then
        t="$t [!] правила файрвола пропали: wlan1 trust-reapply"
    fi
    echo "$t"
}

trust_set() {   # $1 = профиль, $2 = yes | no
    p="$1"; want="$2"
    [ -f "$DIR/$p.conf" ] || { echo "нет профиля '$p' (посмотри: wlan1 list)"; return 1; }
    mkdir -p "$SYNC_DIR" 2>/dev/null || { echo "папка $SYNC_DIR недоступна"; return 1; }
    if [ "$want" = yes ]; then
        profile_is_open "$p" && { echo "$p: открытую сеть (без пароля) нельзя сделать доверенной"; return 1; }
        src="$SYNC_DIR/$p-not_trusted.txt"; dst="$SYNC_DIR/$p-trusted.txt"; word=trusted
    else
        src="$SYNC_DIR/$p-trusted.txt"; dst="$SYNC_DIR/$p-not_trusted.txt"; word=not_trusted
    fi
    net_status_init "$p"
    if [ -f "$src" ] && [ -f "$dst" ]; then rm -f "$src"
    elif [ -f "$src" ]; then mv "$src" "$dst"
    elif [ -f "$dst" ]; then echo "$p: уже $word"
    fi
    wlog "TRUST профиль=$p -> $word"
    echo "$p: $word ($(basename "$dst"))"
    if [ -f "$SESSION" ] && alive "$WPA_PID"; then
        cur=$(sed -n "s/^S_PROFILE='\(.*\)'$/\1/p" "$SESSION")
        if [ "$cur" = "$p" ]; then
            trust_decide "$p"; sess_set S_TRUST "$TRUST_TEXT"
            echo "применено сразу: $TRUST_TEXT"
            echo "(MAC и имя в DHCP сменятся при следующем подключении: wlan1 on $p)"
        fi
    fi
}

cmd_trust() {   # $1 = yes | no ; $2 = сеть (необязательно)
    want="$1"; shift
    if [ -n "$1" ]; then trust_set "$(safename "$1")" "$want"; return; fi
    cur=""; [ -f "$SESSION" ] && alive "$WPA_PID" && cur=$(sed -n "s/^S_PROFILE='\(.*\)'$/\1/p" "$SESSION")
    i=0; : > /tmp/wlan1-trust.list
    printf '%2s  %-18s %-12s %s\n' "#" "profile" "state" ""
    for f in "$DIR"/*.conf; do
        [ -f "$f" ] || continue
        i=$((i+1)); n=$(basename "$f" .conf)
        echo "$i|$n" >> /tmp/wlan1-trust.list
        st=not_trusted; is_trusted "$n" && st=trusted
        mark=""; [ "$n" = "$cur" ] && mark="<- сейчас подключена"
        printf '%2s  %-18s %-12s %s\n' "$i" "$n" "$st" "$mark"
    done
    [ $i -gt 0 ] || { echo "сохранённых сетей нет"; return 0; }
    [ "$want" = yes ] && w=trust || w=untrust
    if [ -n "$cur" ]; then printf 'Номер сети для %s (0 = выход, Enter = текущая %s): ' "$w" "$cur"; else printf 'Номер сети для %s (0 или Enter = отмена): ' "$w"; fi
    read -r N
    [ "$N" = 0 ] && return 0
    if [ -z "$N" ]; then [ -n "$cur" ] && trust_set "$cur" "$want"; return 0; fi
    name=$(awk -F'|' -v n="$N" '$1==n{print $2}' /tmp/wlan1-trust.list)
    [ -n "$name" ] || { echo "нет такого номера"; return 1; }
    trust_set "$name" "$want"
}

cmd_trust_reapply() {   # после перезагрузки файрвола вернуть правила доверия
    [ -f "$SESSION" ] && alive "$WPA_PID" || exit 0
    p=$(sed -n "s/^S_PROFILE='\(.*\)'$/\1/p" "$SESSION")
    trust_decide "$p"; sess_set S_TRUST "$TRUST_TEXT"
    wlog "TRUST правила файрвола восстановлены: $TRUST_TEXT"
}

cmd_trust_init() {   # создать файлы статуса для уже сохранённых сетей
    for f in "$DIR"/*.conf; do [ -f "$f" ] && net_status_init "$(basename "$f" .conf)"; done
    echo "файлы статуса созданы в $SYNC_DIR"
}

# ---------- сессия (журнал, статус, трафик) ----------
session_begin() {   # $1 = профиль
    LOG_ADAPTER=$(adapter_id); echo "$LOG_ADAPTER" > "$ADAPTER_FILE"
    printf "S_PROFILE='%s'\nS_START='%s'\nS_STARTTXT='%s'\nS_RX0='%s'\nS_TX0='%s'\nS_ADAPTER='%s'\nS_READY='0'\nS_IDENT=''\nS_TRUST=''\n" \
        "$1" "$(date +%s)" "$(now)" "$(bytes rx_bytes)" "$(bytes tx_bytes)" "$LOG_ADAPTER" > "$SESSION"
    wlog "ON    профиль=$1 адаптер=$LOG_ADAPTER"
}

session_connected() {
    wlog "WIFI  подключено: SSID=$(link_info | sed -n 's/^[[:space:]]*SSID: //p') BSSID=$(link_info | sed -n 's/^Connected to \([^ ]*\).*/\1/p') канал=$(iw dev "$IF" info 2>/dev/null | sed -n 's/^[[:space:]]*channel //p')"
}

session_ready() {   # $1 = профиль; адрес и маршруты уже есть
    n="$1"
    trust_decide "$n"
    sess_set S_READY 1
    sess_set S_TRUST "$TRUST_TEXT"
    wlog "IP    адрес=$(ifip "$IF") шлюз=$(ip route show table "$TBL" 2>/dev/null | awk '/^default/{print $3}') DNS=$(cat "$DNS_FILE" 2>/dev/null | tr '\n' ' ')"
    wlog "TRUST $TRUST_TEXT"
    status_write "$n"
    ( sleep "$SETTLE_SECS"; [ -f "$SESSION" ] && status_write "$n" ) >/dev/null 2>&1 &
    echo $! > "$SETTLE_PID"
}

session_end() {
    [ -f "$SESSION" ] || return 0
    . "$SESSION" 2>/dev/null
    [ -f "$SETTLE_PID" ] && kill "$(cat "$SETTLE_PID")" 2>/dev/null; rm -f "$SETTLE_PID"
    dur=$(( $(date +%s) - S_START )); [ "$dur" -ge 0 ] || dur=0
    rx=$(( $(bytes rx_bytes) - S_RX0 )); [ "$rx" -ge 0 ] || rx=$(bytes rx_bytes)
    tx=$(( $(bytes tx_bytes) - S_TX0 )); [ "$tx" -ge 0 ] || tx=$(bytes tx_bytes)
    sum=$(awk -v d="$dur" -v r="$rx" -v t="$tx" 'function h(b){return (b < 1048576) ? sprintf("%.0f КБ", b/1024) : sprintf("%.1f МБ", b/1048576)} BEGIN{printf "%02d:%02d:%02d, получено %s, отправлено %s", d/3600, (d%3600)/60, d%60, h(r), h(t)}')
    if [ "$S_READY" = 1 ]; then
        connected && status_write "$S_PROFILE" "$sum"
        wlog "OFF   профиль=$S_PROFILE длительность: $sum"
    else
        wlog "OFF   профиль=$S_PROFILE сеанс не состоялся ($sum)"
    fi
    trust_rules_del
    rm -f "$SESSION" "$ADAPTER_FILE"
}

# ---------- личность: настоящая у доверенных, случайная у остальных ----------
apply_identity() {   # $1 = профиль; MAC меняется только на опущенном интерфейсе
    ip link set dev "$IF" down 2>/dev/null
    REAL=$(cat /sys/class/net/$IF/phy80211/macaddress 2>/dev/null)
    [ -n "$REAL" ] || REAL=$(cat /sys/class/net/$IF/address)
    if is_trusted "$1"; then
        NEWMAC="$REAL"; HN=$(cat /proc/sys/kernel/hostname); VEND="udhcp 1.33.2"; MODE="настоящие MAC и имя (сеть trusted)"
    else
        NEWMAC=$(rand_mac); HN=$(pick_hostname); VEND="$DHCP_VENDOR"; MODE="маскировка"
    fi
    ip link set dev "$IF" address "$NEWMAC" 2>/dev/null || { echo "(не удалось сменить MAC, работаю с текущим)"; NEWMAC=$(cat /sys/class/net/$IF/address); }
    echo "$HN" > /var/run/wlan1.hostname
    [ -f "$SESSION" ] && sess_set S_IDENT "$MODE: MAC=$NEWMAC имя=$HN"
    wlog "ID    $MODE MAC=$NEWMAC имя=$HN"
}

cmd_del() {
    [ -f "$DIR/$1.conf" ] || { echo "нет профиля $1"; exit 1; }
    rm -f "$DIR/$1.conf" && echo "удалён: $1"
    rm -f "$SYNC_DIR/$1-trusted.txt" "$SYNC_DIR/$1-not_trusted.txt" 2>/dev/null
    wlog "DEL   профиль=$1 удалён"
}

# справка (usage) находится в главном скрипте /usr/bin/wlan1 (раньше переопределялась здесь)

# ---------- сканирование: интерфейс (переопределяет функции основного скрипта) ----------
SCAN_COL=20      # ширина колонки с именем сети (в знаках экрана)

ssid_cell() {   # $1 = hex SSID, $2 = ширина: текст, обрезанный по символам и дополненный пробелами
    r=$(printf '%s' "$1" | awk -v max="$2" '
    function hv(c) { return index("0123456789abcdef", c) - 1 }
    {
        s = tolower($0); n = int(length(s) / 2); cnt = 0; tot = 0
        for (i = 1; i <= n; i++) b[i] = hv(substr(s, 2*i-1, 1)) * 16 + hv(substr(s, 2*i, 1))
        i = 1
        while (i <= n) {
            v = b[i]; len = 1; cw = 1; keep = 1
            if (v < 128) { if (v < 32 || v == 127) keep = 0 }
            else if (v >= 240) { len = 4; cw = 2 }
            else if (v >= 224) {
                len = 3; cw = (v >= 227) ? 2 : 1
                if (v == 226 && ((b[i+1] == 128 && ((b[i+2] >= 139 && b[i+2] <= 143) || (b[i+2] >= 170 && b[i+2] <= 174))) || (b[i+1] == 129 && b[i+2] >= 166 && b[i+2] <= 169))) keep = 0
                if (v == 239 && b[i+1] == 184 && (b[i+2] == 142 || b[i+2] == 143)) keep = 0
            }
            else if (v >= 194) { len = 2; if (v == 194 && b[i+1] < 160) keep = 0 }
            else { i++; continue }
            if (i + len - 1 > n) break
            if (keep) { cnt++; st[cnt] = i; ln[cnt] = len; wd[cnt] = cw; tot += cw }
            i += len
        }
        lim = (tot > max) ? max - 1 : max
        w = 0; out = ""
        for (k = 1; k <= cnt; k++) { if (w + wd[k] > lim) break; out = out substr(s, 2*st[k]-1, 2*ln[k]); w += wd[k] }
        if (tot > max) { out = out "7e"; w++ }
        print "h" out " " (max - w)
    }')
    hx=${r%% *}; pad=${r##* }; hx=${hx#h}
    printf '%s' "$(ssid_show "$hx")"
    [ "$pad" -gt 0 ] 2>/dev/null && printf "%${pad}s" ""
}

scan_passes() {   # $1 = секунд, $2 = probe; при подключённой сети между проходами пауза
    T=${1:-$SCAN_SECS}; : > "$SCAN_RAW"
    t0=$(date +%s); first=1; empty=0; SCAN_STUCK=0
    gap=0; [ -n "$(cur_profile)" ] && gap=2
    while :; do
        sz0=$(wc -c < "$SCAN_RAW")
        if [ $first = 1 ]; then
            iw dev "$IF" scan flush >> "$SCAN_RAW" 2>/dev/null || iw dev "$IF" scan >> "$SCAN_RAW" 2>/dev/null
            first=0
        else
            iw dev "$IF" scan >> "$SCAN_RAW" 2>/dev/null
        fi
        [ "$2" = probe ] && probe_saved
        sz1=$(wc -c < "$SCAN_RAW")
        if [ "$sz1" -gt "$sz0" ]; then empty=0; else empty=$((empty+1)); sleep 1; fi
        printf '.'
        if [ "$empty" -ge 3 ]; then SCAN_STUCK=1; break; fi
        [ $(( $(date +%s) - t0 )) -ge "$T" ] && break
        [ "$gap" -gt 0 ] && sleep "$gap"
    done
}

# ---------- архив сканов ----------
# строка: hex_SSID|виден(текст)|сигнал|канал|ширина|подключались(текст)|виден(epoch)|подключались(epoch)
arch_put() {   # $1=hex $2=виден $3=сигнал $4=канал $5=ширина $6=подключались $7=виден(epoch) $8=подключались(epoch); пустое — не менять
    [ -n "$1" ] || return 0
    mkdir -p "$(dirname "$ARCHIVE_FILE")" 2>/dev/null; touch "$ARCHIVE_FILE" 2>/dev/null || return 0
    ap_tmp=$ARCHIVE_FILE.tmp.$$
    awk -F'|' -v h="$1" -v a="$2" -v b="$3" -v c="$4" -v d="$5" -v e="$6" -v f7="$7" -v f8="$8" '
        BEGIN { OFS = "|" }
        $1 == h { f = 1; if (a != "") $2 = a; if (b != "") $3 = b; if (c != "") $4 = c; if (d != "") $5 = d
                  if (e != "") $6 = e; if (f7 != "") $7 = f7; if (f8 != "") $8 = f8 }
        { print }
        END { if (!f) print h, a, b, c, d, e, f7, f8 }' "$ARCHIVE_FILE" > "$ap_tmp" && mv "$ap_tmp" "$ARCHIVE_FILE" || rm -f "$ap_tmp"
}

arch_snapshot() {   # после parse_scan: снимок эфира — добавить новые сети, обновить сигнал/канал/ширину/время у известных
    [ -s "$SCAN_LIST" ] || return 0
    mkdir -p "$(dirname "$ARCHIVE_FILE")" 2>/dev/null; touch "$ARCHIVE_FILE" 2>/dev/null || return 0
    as_ts=""; as_ep=""
    if [ "$(date +%s)" -gt "$MIN_VALID_TIME" ]; then as_ts=$(date "+$LOG_DATE_FMT"); as_ep=$(date +%s); fi   # часы не синхронизированы — время не трогаем
    as_tmp=$ARCHIVE_FILE.tmp.$$
    awk -F'|' -v ts="$as_ts" -v ep="$as_ep" '
        BEGIN { OFS = "|" }
        FILENAME == ARGV[1] { rec[$1] = $0; ord[++n] = $1; next }
        { hex = $7; if (hex == "" || (hex in cur)) next
          cur[hex] = 1
          known = (hex in rec)   # проверка ДО обращения к rec[hex]: обращение создаёт элемент
          split(known ? rec[hex] : "", f, "|")
          st = (ts != "") ? ts : f[2]; se = (ep != "") ? ep : f[7]
          if (!known) ord[++n] = hex
          rec[hex] = hex OFS st OFS $2 OFS $4 OFS $5 OFS f[6] OFS se OFS f[8] }
        END { for (i = 1; i <= n; i++) print rec[ord[i]] }' "$ARCHIVE_FILE" "$SCAN_LIST" > "$as_tmp" && mv "$as_tmp" "$ARCHIVE_FILE" || rm -f "$as_tmp"
}

arch_connected() {   # $1 = файл профиля: запомнить время удачного подключения и текущие сигнал/канал/ширину
    ac_hex=$(profile_hex "$1"); [ -n "$ac_hex" ] || return 0
    [ "$(date +%s)" -gt "$MIN_VALID_TIME" ] || return 0   # часы не синхронизированы — время не пишем
    ac_sig=$(link_info | sed -n 's/^[[:space:]]*signal: \(-\{0,1\}[0-9]*\).*/\1/p' | head -n1)
    ac_cw=$(iw dev "$IF" info 2>/dev/null | sed -n 's/^[[:space:]]*channel \([0-9]*\) .*width: \([0-9]*\) MHz.*/\1|\2/p' | head -n1)
    ac_ts=$(date "+$LOG_DATE_FMT"); ac_ep=$(date +%s)
    arch_put "$ac_hex" "$ac_ts" "$ac_sig" "${ac_cw%%|*}" "${ac_cw#*|}" "$ac_ts" "$ac_ep" "$ac_ep"
}

arch_get() { awk -F'|' -v h="$1" '$1 == h { print; exit }' "$ARCHIVE_FILE" 2>/dev/null; }

arch_conn_fallback() {   # время подключения из файла статуса сети (данные до появления архива)
    for sf in "$SYNC_DIR/$1-trusted.txt" "$SYNC_DIR/$1-not_trusted.txt"; do
        [ -f "$sf" ] || continue
        sv=$(sed -n 's/^Последнее подключение:[[:space:]]*//p' "$sf" | head -n1)
        [ -n "$sv" ] || continue
        printf '%s\n' "$sv" | sed 's/^\([0-9]\{4\}\)-\([0-9]\{2\}\)-\([0-9]\{2\}\) \([0-9]\{2\}\):\([0-9]\{2\}\):\([0-9]\{2\}\).*/\1.\3.\2 \4-\5-\6/'
        return 0
    done
}

scan_missing_block() {   # блок «Сохранённые, но не обнаруженные»; пишет $MISS_LIST: номер|профиль|hex
    : > "$MISS_LIST"; : > /tmp/wlan1-missing.raw
    for f in "$DIR"/*.conf; do
        [ -f "$f" ] || continue
        sm_name=$(basename "$f" .conf); sm_hex=$(profile_hex "$f")
        [ -n "$sm_hex" ] || continue
        awk -F'|' -v h="$sm_hex" '$7 == h { f = 1; exit } END { exit !f }' "$SCAN_LIST" && continue   # в эфире найдена
        sm_ce=$(arch_get "$sm_hex" | cut -d'|' -f8)
        printf '%012d|%s|%s\n' "${sm_ce:-0}" "$sm_name" "$sm_hex" >> /tmp/wlan1-missing.raw
    done
    [ -s /tmp/wlan1-missing.raw ] || return 0
    sort -r /tmp/wlan1-missing.raw > /tmp/wlan1-missing.sorted
    sm_k=$(awk -F'|' '{ if ($1 + 0 > m) m = $1 + 0 } END { print m + 0 }' "$SCAN_LIST")
    echo
    echo "Сохранённые, но не обнаруженные (данные из архива, для справки):"
    printf " %2s  %-${SCAN_COL}s %4s  %2s  %3s  %s  %s\n" "#" "SSID" "dBm" "ch" "MHz" "подключались       " "виден"
    while IFS='|' read -r sm_ce sm_name sm_hex; do
        sm_k=$((sm_k+1))
        sm_rec=$(arch_get "$sm_hex")
        sm_sig=$(echo "$sm_rec" | cut -d'|' -f3); sm_ch=$(echo "$sm_rec" | cut -d'|' -f4); sm_w=$(echo "$sm_rec" | cut -d'|' -f5)
        sm_seen=$(echo "$sm_rec" | cut -d'|' -f2); sm_ct=$(echo "$sm_rec" | cut -d'|' -f6)
        [ -n "$sm_ct" ] || sm_ct=$(arch_conn_fallback "$sm_name")
        printf ' %2s  %s %4s  %2s  %3s  %-19s  %s\n' "$sm_k" "$(ssid_cell "$sm_hex" "$SCAN_COL")" "${sm_sig:--}" "${sm_ch:--}" "${sm_w:--}" "${sm_ct:--}" "${sm_seen:--}"
        echo "$sm_k|$sm_name|$sm_hex" >> "$MISS_LIST"
    done < /tmp/wlan1-missing.sorted
    echo "(сигнал, канал и ширина — из последнего скана, где сеть была видна; обновляются при каждом сканировании: $ARCHIVE_FILE)"
}

cmd_scan() {
    [ -d "/sys/class/net/$IF" ] || { echo "интерфейс $IF не найден"; exit 1; }
    T="${1:-$SCAN_SECS}"
    case "$T" in ''|*[!0-9]*) echo "использование: wlan1 scan [секунд]"; exit 1;; esac
    while :; do
        WAS_DOWN=0
        if ! ip link show "$IF" | grep -q '[<,]UP[,>]'; then
            WAS_DOWN=1; mac_scan
            ip link set "$IF" up; sleep 1
        fi
        printf 'сканирую эфир ~%s с ' "$T"
        scan_passes "$T"
        echo
        [ $WAS_DOWN = 1 ] && ip link set "$IF" down
        if [ ! -s "$SCAN_RAW" ]; then
            echo "скан ничего не вернул: адаптер не отвечает на сканирование."
            echo "попробуй: wlan1 off; wlan1 reset   (программный перезапуск USB-адаптера)"
            exit 1
        fi
        parse_scan
        [ -s "$SCAN_LIST" ] || { echo "сетей не найдено"; exit 1; }
        arch_snapshot
        curp=$(cur_profile); curhex=""; [ -n "$curp" ] && curhex=$(profile_hex "$DIR/$curp.conf")
        echo
        printf " %2s  %-${SCAN_COL}s %4s  %2s  %3s  %s\n" "#" "SSID" "dBm" "ch" "MHz" "security"
        while IFS='|' read -r n sig ssid ch w sec hex; do
            note=""; case "$sec" in WPA3|EAP|WEP) note="  (не поддерживается)";; esac
            [ -n "$(saved_profile "$hex" "$ssid")" ] && note="$note  [sav]"
            mark=" "; [ -n "$curhex" ] && [ "$hex" = "$curhex" ] && mark="*"
            printf '%s%2s  %s %4s  %2s  %3s  %s%s\n' "$mark" "$n" "$(ssid_cell "$hex" "$SCAN_COL")" "$sig" "$ch" "$w" "$sec" "$note"
        done < "$SCAN_LIST"
        echo "(* подключены сейчас; [sav] сохранена; MHz ширина канала точки; wlan1 scan 20 дольше и тщательнее)"
        scan_missing_block
        [ "$SCAN_STUCK" = 1 ] && echo "(!) адаптер перестал отвечать на скан; если подключение не работает: wlan1 off; wlan1 reset"
        echo
        printf 'Номер сети (0 - скан заново; Enter - выход без подключения): '; read -r N
        case "$N" in 0) continue ;; ''|q|Q) exit 0 ;; esac
        break
    done
    MISS=$(awk -F'|' -v n="$N" '$1 == n { print $2; exit }' "$MISS_LIST" 2>/dev/null)
    if [ -n "$MISS" ]; then   # выбрана сохранённая сеть, которой сейчас нет в эфире
        [ "$MISS" = "$curp" ] && { echo "уже подключены к $MISS"; exit 0; }
        echo "сеть $MISS сейчас не обнаружена в эфире — пробую подключиться (точка может не найтись)"
        cmd_on "$MISS"; exit 0
    fi
    LINE=$(awk -F'|' -v n="$N" '$1 == n' "$SCAN_LIST")
    [ -n "$LINE" ] || { echo "нет такого номера"; exit 1; }
    SSID=$(echo "$LINE" | cut -d'|' -f3)
    SEC=$(echo "$LINE" | cut -d'|' -f6)
    HEX=$(echo "$LINE" | cut -d'|' -f7)
    case "$SEC" in WPA3|EAP|WEP) echo "защита $SEC не поддерживается адаптером/wpad-mini"; exit 1 ;; esac
    P=$(saved_profile "$HEX" "$SSID")
    if [ -n "$P" ]; then
        echo "сеть уже сохранена (профиль $P), пароль не нужен"
        printf 'Пароль изменился? [y/N] '; read -r ch
        case "$ch" in y|Y) ;; *)
            [ "$P" = "$curp" ] && { echo "уже подключены к $P"; exit 0; }
            cmd_on "$P"; exit 0 ;; esac
    fi
    PASS=""
    if [ "$SEC" != open ]; then
        ask_pass || exit 1
        [ -n "$PASS" ] || { echo "для защищённой сети нужен пароль"; exit 1; }
    fi
    DEF=$(safename "$(ssid_show "$HEX")")
    case "$DEF" in *[A-Za-z0-9]*) ;; *) DEF="net-$(echo "$HEX" | cut -c1-6)" ;; esac
    printf 'Имя профиля [%s]: ' "$DEF"; read -r NAME
    NAME=$(safename "${NAME:-$DEF}")
    [ -f "$DIR/$NAME.conf" ] && echo "профиль $NAME уже есть, перезаписываю"
    write_profile "$NAME" "$HEX" "$PASS"
    echo "сохранено: $DIR/$NAME.conf"
    ask_connect "$NAME"
}

cmd_saved() {
    n=0; curp=$(cur_profile)
    printf " %2s  %-16s %-${SCAN_COL}s %-4s %-6s %s\n" "#" "profile" "SSID" "sec" "hidden" "trusted"
    for f in "$DIR"/*.conf; do
        [ -f "$f" ] || continue
        n=$((n+1)); name=$(basename "$f" .conf)
        if grep -q 'key_mgmt=NONE' "$f"; then sc=open; else sc=WPA; fi
        if grep -q 'scan_ssid=1' "$f"; then hid=yes; else hid=-; fi
        trs=-; is_trusted "$name" && trs=yes
        mark=" "; [ "$name" = "$curp" ] && mark="*"
        printf '%s%2s  %-16s %s %-4s %-6s %s\n' "$mark" "$n" "$name" "$(ssid_cell "$(profile_hex "$f")" "$SCAN_COL")" "$sc" "$hid" "$trs"
    done
    [ $n -gt 0 ] || echo "сохранённых сетей нет (wlan1 scan или wlan1 add <имя>)"
}

cmd_saved_scan() {
    [ -d "/sys/class/net/$IF" ] || { echo "интерфейс $IF не найден"; exit 1; }
    T="${1:-$SCAN_SECS}"
    case "$T" in ''|*[!0-9]*) echo "использование: wlan1 saved scan [секунд]"; exit 1;; esac
    ls "$DIR"/*.conf >/dev/null 2>&1 || { echo "сохранённых сетей нет"; exit 1; }
    saved_ssids_file
    WAS_DOWN=0
    if ! ip link show "$IF" | grep -q '[<,]UP[,>]'; then WAS_DOWN=1; mac_scan; ip link set "$IF" up; sleep 1; fi
    printf 'ищу сохранённые сети ~%s с (с направленными запросами) ' "$T"
    scan_passes "$T" probe
    echo
    [ $WAS_DOWN = 1 ] && ip link set "$IF" down
    [ -s "$SCAN_RAW" ] || { echo "скан ничего не вернул: wlan1 off; wlan1 reset"; exit 1; }
    parse_scan
    arch_snapshot
    : > /tmp/wlan1-saved.found; : > /tmp/wlan1-saved.miss
    for f in "$DIR"/*.conf; do
        [ -f "$f" ] || continue
        name=$(basename "$f" .conf); hex=$(profile_hex "$f")
        L=$(awk -F'|' -v h="$hex" '$7 == h {print; exit}' "$SCAN_LIST" 2>/dev/null)
        if [ -n "$L" ]; then
            echo "$(echo "$L" | cut -d'|' -f2)|$name|$hex|$(echo "$L" | cut -d'|' -f4)|$(echo "$L" | cut -d'|' -f6)" >> /tmp/wlan1-saved.found
        else
            echo "-|$name|$hex|-|-" >> /tmp/wlan1-saved.miss
        fi
    done
    sort_sig < /tmp/wlan1-saved.found > "$SAVED_ALL"
    cat /tmp/wlan1-saved.miss >> "$SAVED_ALL"
    curp=$(cur_profile)
    echo
    printf " %2s  %-16s %-${SCAN_COL}s %4s  %2s  %s\n" "#" "profile" "SSID" "dBm" "ch" "status"
    i=0
    while IFS='|' read -r sig name hex ch sec; do
        i=$((i+1))
        if [ "$sig" = "-" ]; then st="не найдена"; else st="доступна ($sec)"; fi
        mark=" "; [ "$name" = "$curp" ] && mark="*"
        printf '%s%2s  %-16s %s %4s  %2s  %s\n' "$mark" "$i" "$name" "$(ssid_cell "$hex" "$SCAN_COL")" "$sig" "$ch" "$st"
    done < "$SAVED_ALL"
    [ "$SCAN_STUCK" = 1 ] && echo "(!) адаптер перестал отвечать на скан; если подключение не работает: wlan1 off; wlan1 reset"
    echo
    printf 'Номер для подключения (0 или Enter - выход): '; read -r N
    case "$N" in ''|0|q|Q) exit 0 ;; esac
    name=$(awk -F'|' -v n="$N" 'NR == n {print $2}' "$SAVED_ALL")
    [ -n "$name" ] || { echo "нет такого номера"; exit 1; }
    [ "$name" = "$curp" ] && { echo "уже подключены к $name"; exit 0; }
    cmd_on "$name"
}

cmd_reset() {   # программный перезапуск USB-адаптера (снять и снова выдать авторизацию устройству)
    cmd_off quiet
    d=$(cd -P "/sys/class/net/$IF/device/.." 2>/dev/null && pwd)
    if [ ! -w "$d/authorized" ]; then
        echo "не нашёл USB-устройство адаптера (интерфейса $IF нет)."
        echo "найди порт: lsusb -t ; затем: echo 0 > /sys/bus/usb/devices/<порт>/authorized; sleep 2; echo 1 > .../authorized"
        return 1
    fi
    echo "перезапускаю USB-устройство $(basename "$d")..."
    echo 0 > "$d/authorized"; sleep 2; echo 1 > "$d/authorized"
    i=0; while [ ! -d "/sys/class/net/$IF" ] && [ $i -lt 20 ]; do sleep 1; i=$((i+1)); done
    if [ -d "/sys/class/net/$IF" ]; then
        echo "адаптер вернулся: $IF ($(adapter_id))"; wlog "RESET USB-устройство $(basename "$d") перезапущено, адаптер вернулся"
    else
        echo "адаптер не вернулся за 20 с: переткни его физически и пришли dmesg | tail -n 30"; wlog "RESET USB-устройство $(basename "$d") перезапущено, адаптер НЕ вернулся"
    fi
}

sort_sig() {   # строки "сигнал|...": сортировка по убыванию сигнала (BusyBox sort не понимает -k1,1nr)
    awk -F'|' '{printf "%05d|%s\n", 1000 + $1, $0}' | sort -r | cut -d'|' -f2-
}
