#!/bin/sh
# SPDX-License-Identifier: Unlicense
# Установщик wlan1 для OpenWrt: зависимости (opkg) + файлы + каталог профилей.
#
#   sh install.sh [--no-deps] [--pkgs "пакет1 пакет2"] [--ref ветка|тег]
#
#   --no-deps     не трогать opkg (только скопировать файлы)
#   --pkgs "..."  дополнительные пакеты, например драйвер адаптера: --pkgs kmod-rtl8187
#   --ref REF     ветка или тег репозитория для загрузки файлов (по умолчанию main)
#
# Запуск без клонирования репозитория:
#   wget -O /tmp/install.sh https://raw.githubusercontent.com/alexdoset/OpenWRT_wlan1-proxy/main/install.sh
#   sh /tmp/install.sh
REPO_RAW="https://raw.githubusercontent.com/alexdoset/OpenWRT_wlan1-proxy"
REF=main
NO_DEPS=0
EXTRA_PKGS=""

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --no-deps) NO_DEPS=1 ;;
        --pkgs)    [ $# -ge 2 ] || { echo "--pkgs требует список пакетов"; exit 1; }; shift; EXTRA_PKGS=$1 ;;
        --ref)     [ $# -ge 2 ] || { echo "--ref требует ветку или тег"; exit 1; }; shift; REF=$1 ;;
        -h|--help) usage; exit 0 ;;
        *)         echo "неизвестный параметр: $1"; usage; exit 1 ;;
    esac
    shift
done

[ "$(id -u)" = 0 ] || { echo "нужен root"; exit 1; }
[ -f /etc/openwrt_release ] || { echo "это не OpenWrt (нет /etc/openwrt_release) — установка остановлена"; exit 1; }

# ---- откуда брать файлы: из каталога установщика или с GitHub ----
SRC=""
D=$(dirname "$0")
if [ -f "$D/install.sh" ] && [ -f "$D/wlan1" ]; then SRC=$D; fi

fetch() {   # $1 = url, $2 = файл назначения
    if command -v uclient-fetch >/dev/null 2>&1; then uclient-fetch -q -O "$2" "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then wget -q -O "$2" "$1" 2>/dev/null
    elif command -v curl >/dev/null 2>&1; then curl -fsSL -o "$2" "$1" 2>/dev/null
    else return 1
    fi
}

TMP=""
if [ -z "$SRC" ]; then
    TMP=/tmp/wlan1-install.$$
    mkdir -p "$TMP/lib" "$TMP/examples" || exit 1
    echo "загружаю файлы ($REF) с GitHub..."
    fetch "$REPO_RAW/$REF/wlan1" "$TMP/wlan1" || { echo "не удалось скачать wlan1 (нет сети/HTTPS?)"; rm -rf "$TMP"; exit 1; }
    for f in lib/wlan1-lib.sh lib/wlan1-dhcp.sh examples/names.txt; do
        fetch "$REPO_RAW/$REF/$f" "$TMP/$f" || rm -f "$TMP/$f"
    done
    SRC=$TMP
fi

# ---- зависимости ----
if [ "$NO_DEPS" = 0 ]; then
    need=""
    need_wpad=0
    command -v iw >/dev/null 2>&1             || need="$need iw"
    command -v curl >/dev/null 2>&1           || need="$need curl"
    command -v 3proxy >/dev/null 2>&1         || need="$need 3proxy"
    command -v wpa_supplicant >/dev/null 2>&1 || need_wpad=1
    opkg list-installed 2>/dev/null | grep -q '^ip-full ' || need="$need ip-full"   # нужен ip rule ... uidrange
    [ -s /etc/ssl/certs/ca-certificates.crt ] || need="$need ca-bundle"            # проверка сертификатов в wlan1 test
    need="$need $EXTRA_PKGS"
    need=$(echo "$need" | xargs)
    if [ -n "$need" ] || [ "$need_wpad" = 1 ]; then
        opkg update || echo "ВНИМАНИЕ: opkg update не удался, пробую с локальным списком"
        if [ "$need_wpad" = 1 ]; then
            # имя пакета зависит от версии OpenWrt: берём первый доступный
            for w in wpad-basic-mbedtls wpad-basic-wolfssl wpad-basic wpad-mini; do
                if opkg list "$w" 2>/dev/null | grep -q "^$w "; then need="$need $w"; break; fi
            done
        fi
        echo "ставлю пакеты: $need"
        # shellcheck disable=SC2086
        opkg install $need || echo "ВНИМАНИЕ: часть пакетов не установилась — проверьте вывод выше"
        # пакетная служба 3proxy нам не нужна: скрипт запускает свой экземпляр со своим конфигом
        case " $need " in
            *" 3proxy "*) [ -x /etc/init.d/3proxy ] && { /etc/init.d/3proxy stop >/dev/null 2>&1; /etc/init.d/3proxy disable >/dev/null 2>&1; } ;;
        esac
    else
        echo "нужные пакеты уже установлены"
    fi
    command -v iptables >/dev/null 2>&1 || echo "ВНИМАНИЕ: нет iptables — режим доверия (trust) работать не будет (рассчитан на fw3/iptables, OpenWrt 21.02)"
    [ -x /bin/ipcalc.sh ] || echo "ВНИМАНИЕ: нет /bin/ipcalc.sh — обработчик DHCP не сможет добавить маршрут подсети"
    if ! lsmod 2>/dev/null | grep -qE 'rtl8187|mt76|rt2800|ath9k_htc|carl9170|rtl8xxxu|rtl8192'; then
        echo "ПОДСКАЗКА: драйвер USB Wi-Fi адаптера не обнаружен среди загруженных модулей."
        echo "  Вставьте адаптер и поставьте драйвер, например: opkg install kmod-rt2800-usb (Ralink) или kmod-rtl8187 (см. README)"
    fi
fi

# ---- файлы ----
inst() {   # $1 = источник, $2 = назначение
    tr -d '\r' < "$1" > "$2.new" && chmod +x "$2.new" && mv -f "$2.new" "$2" && echo "установлен: $2"
}
inst "$SRC/wlan1" /usr/bin/wlan1 || { echo "не удалось установить /usr/bin/wlan1"; exit 1; }
for lf in wlan1-lib.sh wlan1-dhcp.sh; do
    if [ -f "$SRC/lib/$lf" ]; then inst "$SRC/lib/$lf" "/usr/lib/$lf"
    elif [ -f "/usr/lib/$lf" ]; then echo "оставлен без изменений: /usr/lib/$lf (в наборе его нет)"
    else echo "ВНИМАНИЕ: нет /usr/lib/$lf — скрипту он необходим (положите файл в lib/ репозитория и повторите установку)"
    fi
done

mkdir -p /etc/wlan1 && chmod 700 /etc/wlan1
SYNC=$(sed -n 's/^SYNC_DIR=\([^ #]*\).*/\1/p' /usr/lib/wlan1-lib.sh 2>/dev/null | head -n 1)
if [ -n "$SYNC" ]; then
    if [ -d "$SYNC" ]; then
        if [ ! -f "$SYNC/names.txt" ] && [ -f "$SRC/examples/names.txt" ]; then
            cp "$SRC/examples/names.txt" "$SYNC/names.txt" && echo "создан пример списка имён: $SYNC/names.txt"
        fi
    else
        echo "ПОДСКАЗКА: папка $SYNC (SYNC_DIR в /usr/lib/wlan1-lib.sh) не существует."
        echo "  Задайте свою в начале wlan1-lib.sh (и PORTS_FILE/LOG_FILE в /usr/bin/wlan1) или создайте её; без names.txt имена будут DESKTOP-XXXXXXX."
    fi
fi
[ -n "$TMP" ] && rm -rf "$TMP"

echo
/usr/bin/wlan1 version 2>/dev/null
echo "готово. Дальше: wlan1 scan  (найти сеть и сохранить профиль),  wlan1 on  (подключиться),  wlan1 help"
