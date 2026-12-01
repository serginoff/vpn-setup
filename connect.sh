#!/usr/bin/env bash
# connect.sh — запускается на ТВОЁМ компьютере (Mac/Linux).
# Спрашивает IP сервера и логин, подключается по SSH (пароль спросит сам SSH,
# один раз) и запускает на сервере setup-vpn.sh.
#
# Скрипт берётся из соседнего файла setup-vpn.sh. Если запускаешь без папки
# (через curl с GitHub), он скачается по SCRIPT_URL.

set -Eeuo pipefail

# Нужно только для запуска через curl (когда рядом нет файла setup-vpn.sh).
SCRIPT_URL="${SCRIPT_URL:-https://raw.githubusercontent.com/serginoff/vpn-setup/main/setup-vpn.sh}"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
if [[ -n "$HERE" && -f "$HERE/setup-vpn.sh" ]]; then
  SCRIPT_TEXT="$(cat "$HERE/setup-vpn.sh")"
else
  SCRIPT_TEXT="$(curl -fsSL "$SCRIPT_URL")"
fi
[[ -n "$SCRIPT_TEXT" ]] || { echo "Не удалось получить setup-vpn.sh" >&2; exit 1; }

read -r -p "IP-адрес сервера: " HOST </dev/tty
read -r -p "Логин [root]: " LOGIN </dev/tty
LOGIN="${LOGIN:-root}"
[[ -n "$HOST" ]] || { echo "Нужен IP-адрес" >&2; exit 1; }

SUDO=""
[[ "$LOGIN" == root ]] || SUDO="sudo"

# Скрипт передаём внутри команды (base64), поэтому нужно одно подключение и один ввод пароля.
# -t нужен, чтобы на сервере работали вопросы и скрытый ввод пароля.
PAYLOAD="$(printf '%s\n' "$SCRIPT_TEXT" | base64 | tr -d '\n')"
exec ssh -t -o StrictHostKeyChecking=accept-new "$LOGIN@$HOST" \
  "f=\$(mktemp); echo '$PAYLOAD' | base64 -d > \"\$f\"; $SUDO bash \"\$f\"; rc=\$?; rm -f \"\$f\"; exit \$rc"
