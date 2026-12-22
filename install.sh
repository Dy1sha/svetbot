#!/bin/sh
# Ставится НА роутере с OpenWrt. Копирует бота, включает автозапуск.
# Запуск:  sh install.sh
set -e
D=/etc/svetbot
SRC=$(dirname "$0")

echo "[*] Проверяю curl..."
if ! command -v curl >/dev/null; then
    opkg update && opkg install curl ca-bundle
fi

mkdir -p "$D"
cp "$SRC/svetbot.sh" "$D/svetbot.sh"
[ -f "$D/config" ] || cp "$SRC/config.example" "$D/config"
chmod 600 "$D/config"

cp "$SRC/svetbot.init" /etc/init.d/svetbot
chmod +x /etc/init.d/svetbot

echo
echo "Готово. Дальше:"
echo "  1) vi $D/config   — вписать TOKEN и CHAT_ID"
echo "  2) /etc/init.d/svetbot enable"
echo "  3) /etc/init.d/svetbot start"
echo "  logread -e svetbot   — смотреть логи"
