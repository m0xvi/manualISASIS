#!/bin/sh
# drive-preflight.sh — проверка готовности Synology NAS к синхронизации общей папки
# через Synology Drive Server (DSM 7.x), без изменения настроек.
#
# Запуск (по SSH, из-под администратора):
#   sudo sh drive-preflight.sh
#   sudo sh drive-preflight.sh Drive
#
# Второй аргумент — имя общей папки для проверки (по умолчанию: Drive).
# Скрипт только читает: версию DSM, список пакетов, статус SynologyDrive,
# прослушиваемые порты, место на томах, состояние корзины общей папки.
# Порты наружу не пробрасывает и ничего не включает — SSH после проверки выключите.

set -u

SHARE="${1:-Drive}"
PKG="SynologyDrive"
FAIL=0
WARN=0

ok()   { echo "[OK]   $*"; }
warn() { echo "[WARN] $*"; WARN=$((WARN + 1)); }
fail() { echo "[FAIL] $*"; FAIL=$((FAIL + 1)); }
info() { echo "[INFO] $*"; }

echo "=== 1. Версия DSM ============================================================"
if [ -f /etc/VERSION ]; then
    # shellcheck disable=SC1091
    . /etc/VERSION
    info "DSM ${majorversion:-?}.${minorversion:-?} (build ${buildnumber:-?}, ${productversion:-unknown})"
else
    warn "/etc/VERSION не найден — это не DSM?"
fi

echo
echo "=== 2. Пакет Synology Drive Server =========================================="
if command -v synopkg >/dev/null 2>&1; then
    if synopkg list --name 2>/dev/null | grep -qx "$PKG"; then
        VER="$(synopkg version "$PKG" 2>/dev/null)"
        ST="$(synopkg status "$PKG" 2>/dev/null)"
        info "Пакет $PKG установлен, версия: ${VER:-неизвестна}"
        case "$ST" in
            *started*) ok "Статус пакета: started" ;;
            *stopped*) fail "Статус пакета: stopped — запустите: sudo synopkg start $PKG" ;;
            *)         warn "Статус пакета нестандартный: $ST" ;;
        esac
    else
        fail "Пакет $PKG не установлен. Центр пакетов -> Synology Drive Server -> Установить."
    fi
else
    warn "synopkg не найден — проверка пакета пропущена."
fi

echo
echo "=== 3. Порты ================================================================="
PORTS="$(netstat -ltn 2>/dev/null | awk 'NR>2 {print $4}')"
if [ -z "$PORTS" ]; then
    warn "netstat недоступен — пропускаю проверку портов."
else
    if echo "$PORTS" | grep -qE '[:.]6690$'; then
        ok "TCP 6690 (синхронизация Synology Drive) слушается."
    else
        fail "TCP 6690 не слушается. Проверьте статус SynologyDrive и настройки порта в Admin Console."
    fi
    if echo "$PORTS" | grep -qE '[:.]5001$'; then
        ok "TCP 5001 (HTTPS DSM) слушается."
    else
        warn "TCP 5001 не слушается. Вход клиента обычно идёт на 5001 — проверьте Порталы входа (DSM)."
    fi
fi

echo
echo "=== 4. Брандмауэр ============================================================"
if [ -x /usr/syno/bin/synofirewall ] && [ -f /etc/synoinfo.conf ]; then
    if grep -qE '^firewall_enable="yes"' /etc/synoinfo.conf 2>/dev/null; then
        warn "Брандмауэр DSM включён. Убедитесь, что для офисной подсети разрешены сервисы DSM (5001) и Synology Drive (6690)."
        info "Правило проверить в: Панель управления -> Безопасность -> Брандмауэр."
    else
        ok "Брандмауэр DSM выключен — порты из LAN не блокируются (но и защиты нет)."
    fi
else
    info "Состояние брандмауэра определить не удалось — проверьте вручную."
fi

echo
echo "=== 5. Место на томах ========================================================"
df -h 2>/dev/null | awk 'NR==1 || /\/volume[0-9]+/ {print "       " $0}'

echo
echo "=== 6. Общая папка ==========================================================="
if [ -d "/volume1/$SHARE" ]; then
    ok "Папка /volume1/$SHARE существует."
    if [ -d "/volume1/$SHARE/@eaDir" ] || [ -d "/volume1/$SHARE/#recycle" ]; then
        ok "Служебные каталоги @eaDir/#recycle присутствуют (индексация/корзина работают)."
    else
        info "Служебных каталогов не видно — на новом томе это нормально до первых удалений."
    fi
    info "Права на папку (ожидается rwx для пользователя синхронизации):"
    ls -ld "/volume1/$SHARE" 2>/dev/null | sed 's/^/       /'
else
    warn "Папка /volume1/$SHARE не найдена. Укажите её имя: sudo sh drive-preflight.sh \"Имя папки\"."
    info "Список общих папок: ls /volume1/"
    ls /volume1/ 2>/dev/null | sed 's/^/       /'
fi

echo
echo "=== 7. Версия клиента на NAS (для справки) ==================================="
DRV_DIR="/var/packages/$PKG/target"
if [ -d "$DRV_DIR" ]; then
    info "Каталог пакета: $DRV_DIR"
    if [ -f "$DRV_DIR/INFO" ]; then
        grep -iE '^(version|package|displayname)=' "$DRV_DIR/INFO" 2>/dev/null | sed 's/^/       /'
    fi
else
    info "Каталог пакета не найден — возможно, пакет не установлен."
fi

echo
echo "=== Итог ====================================================================="
if [ "$FAIL" -gt 0 ]; then
    echo "Блокирующих проблем: $FAIL, предупреждений: $WARN. Исправьте FAIL и повторите проверку."
    echo "После проверки выключите SSH: Панель управления -> Терминал и SNMP."
    exit 1
fi
echo "Блокирующих проблем нет (предупреждений: $WARN). Можно настраивать задачу в Synology Drive Client."
echo "После проверки выключите SSH: Панель управления -> Терминал и SNMP."
exit 0
