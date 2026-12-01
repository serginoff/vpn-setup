#!/usr/bin/env bash
# setup-vpn.sh — запускается НА СЕРВЕРЕ под root.
# Обновляет систему, ставит всё нужное, создаёт нового пользователя, проверяет
# его вход, и только потом закрывает root, включает файрвол и ставит
# панель 3x-ui с готовым VLESS + Reality.
#
# Ubuntu 22.04/24.04, Debian 12.
# Вопросы можно пропустить переменными: ADMIN_USER, ADMIN_PASS, CLIENT, ENDPOINT.
# Необязательно: XRAY_PORT (443), REALITY_TARGET (www.microsoft.com:443),
# XUI_VERSION (версия 3x-ui, по умолчанию последняя).

set -Eeuo pipefail

XRAY_PORT="${XRAY_PORT:-443}"
REALITY_TARGET="${REALITY_TARGET:-www.microsoft.com:443}"   # чей сайт «изображаем»
XUI_VERSION="${XUI_VERSION:-}"
XUI_DIR=/usr/local/x-ui
ENDPOINT="${ENDPOINT:-}"
ROOT_LOCKED=0
ADMIN_USER="${ADMIN_USER:-}"
ADMIN_PASS="${ADMIN_PASS:-}"
CLIENT="${CLIENT:-}"

log()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!! %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mОШИБКА: %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "скрипт остановился на строке $LINENO. $([[ $ROOT_LOCKED == 1 ]] && echo "Вход под ${ADMIN_USER} работает, можно запустить скрипт ещё раз." || echo "Вход под root пока НЕ закрыт.")"' ERR

# Вопросы читаем с терминала, а не из stdin: так работает и запуск через curl.
ask() { # ask "вопрос" "по умолчанию" -> ANSWER
  local v=""
  read -r -p "$1 [$2]: " v </dev/tty || true
  ANSWER="${v:-$2}"
}

# ---------------------------------------------------------------- проверки
preflight() {
  [[ $EUID -eq 0 ]] || die "запусти под root"
  [[ -r /dev/tty ]] || die "нужен интерактивный терминал"
  # shellcheck disable=SC1091
  . /etc/os-release
  [[ "${ID:-}" == ubuntu || "${ID:-}" == debian ]] || die "поддерживаются только Ubuntu и Debian"
  WAN_IF="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  [[ -n "$WAN_IF" ]] || die "не удалось определить сетевой интерфейс"
  SSH_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}')"
  SSH_PORT="${SSH_PORT:-22}"
}

# ---------------------------------------------------------------- шаг 1: система и пакеты
update_and_install() {
  log "Смотрю систему: ${PRETTY_NAME}, ядро $(uname -r)"
  export DEBIAN_FRONTEND=noninteractive
  local apt=(apt-get -y -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confold)

  "${apt[@]}" update
  local pending
  pending="$(apt-get -s upgrade | grep -c '^Inst' || true)"
  if [[ "$pending" -gt 0 ]]; then
    log "Нужно обновить пакетов: $pending — обновляю"
    "${apt[@]}" upgrade
  else
    log "Всё уже актуально, обновлять нечего"
  fi

  log "Ставлю нужные программы"
  "${apt[@]}" install --no-install-recommends \
    ufw fail2ban unattended-upgrades python3-systemd sshpass \
    jq openssl qrencode curl ca-certificates sudo
}

# ---------------------------------------------------------------- шаг 2: новый пользователь
ask_admin() {
  log "Новый пользователь для входа (вместо root)"
  if [[ -z "$ADMIN_USER" ]]; then
    while true; do
      ask "Логин" "admin"
      ADMIN_USER="$ANSWER"
      [[ "$ADMIN_USER" =~ ^[a-z][a-z0-9_-]{0,30}$ && "$ADMIN_USER" != root ]] && break
      warn "логин: маленькие латинские буквы, цифры, - и _, не root"
    done
  fi
  if [[ -z "$ADMIN_PASS" ]]; then
    local p1 p2
    while true; do
      read -r -s -p "Пароль (минимум 12 символов): " p1 </dev/tty; echo
      read -r -s -p "Повтори пароль: " p2 </dev/tty; echo
      [[ "$p1" == "$p2" ]] || { warn "пароли не совпали"; continue; }
      [[ ${#p1} -ge 12 ]] || { warn "слишком короткий, нужно минимум 12 символов"; continue; }
      ADMIN_PASS="$p1"
      break
    done
  fi
  [[ -n "$CLIENT" ]] || { ask "Имя первого устройства для VPN (например phone)" "phone"; CLIENT="$ANSWER"; }
  [[ "$CLIENT" =~ ^[a-zA-Z0-9_-]{1,20}$ ]] || die "имя устройства: латиница, цифры, - и _"
}

create_admin() {
  if id "$ADMIN_USER" &>/dev/null; then
    warn "пользователь $ADMIN_USER уже есть — просто обновлю ему пароль"
  else
    adduser --disabled-password --gecos "" "$ADMIN_USER"
  fi
  printf '%s:%s\n' "$ADMIN_USER" "$ADMIN_PASS" | chpasswd
  usermod -aG sudo "$ADMIN_USER"

  # Если вход под root был по ключу, переносим ключ новому пользователю.
  if [[ -s /root/.ssh/authorized_keys ]]; then
    local ssh_dir="/home/$ADMIN_USER/.ssh"
    install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$ssh_dir"
    install -m 600 -o "$ADMIN_USER" -g "$ADMIN_USER" /root/.ssh/authorized_keys "$ssh_dir/authorized_keys"
  fi
}

# ---------------------------------------------------------------- SSH и проверка входа
write_ssh_config() { # $1 = open (root ещё можно) | closed (root закрыт)
  # Файл 00-..., потому что в sshd побеждает первое значение, а у хостеров
  # бывает 50-cloud-init.conf с другими настройками.
  grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/' /etc/ssh/sshd_config \
    || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
  install -d -m 755 /etc/ssh/sshd_config.d
  {
    echo "PasswordAuthentication yes"
    echo "PubkeyAuthentication yes"
    echo "KbdInteractiveAuthentication no"
    echo "MaxAuthTries 3"
    echo "LoginGraceTime 30"
    echo "X11Forwarding no"
    if [[ "$1" == closed ]]; then
      echo "PermitRootLogin no"
      echo "AllowUsers $ADMIN_USER"
    fi
  } > /etc/ssh/sshd_config.d/00-hardening.conf
  sshd -t || die "конфиг SSH с ошибкой, ничего не применено"
  systemctl reload ssh 2>/dev/null || systemctl reload sshd
}

# Настоящий вход по SSH с паролем на этот же сервер: проверяем и пароль, и права sudo.
check_admin_login() {
  local groups
  groups="$(SSHPASS="$ADMIN_PASS" sshpass -e ssh -p "$SSH_PORT" \
    -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    -o PreferredAuthentications=password -o PubkeyAuthentication=no -o ConnectTimeout=10 \
    "$ADMIN_USER@127.0.0.1" 'id -nG' 2>/dev/null)" || return 1
  grep -qw sudo <<<"$groups"
}

verify_then_lock_root() {
  log "Проверяю вход под $ADMIN_USER"
  write_ssh_config open
  check_admin_login || die "не удалось войти под $ADMIN_USER с этим паролем. Root НЕ закрыт, сервер доступен как раньше."
  echo "Вход под $ADMIN_USER работает, sudo есть."

  log "Закрываю вход под root"
  write_ssh_config closed
  check_admin_login || { write_ssh_config open; die "после закрытия root вход $ADMIN_USER сломался, настройки откатил."; }
  # Сначала сохраняем вывод: при pipefail "sshd -T | grep -q" ложно падает (grep закрывает канал раньше).
  local effective
  effective="$(sshd -T)"
  grep -qi '^permitrootlogin no' <<<"$effective" || die "root не закрылся"
  ROOT_LOCKED=1
  echo "Вход под root закрыт, $ADMIN_USER заходит нормально."
}

# ---------------------------------------------------------------- защита
setup_firewall() {
  log "Включаю файрвол (открыты SSH, VPN и панель)"
  ufw default deny incoming
  ufw default allow outgoing
  ufw limit "${SSH_PORT}/tcp" comment 'ssh'
  ufw allow "${XRAY_PORT}/tcp" comment 'vless'
  # Порт 80 нужен Let's Encrypt: проверка и перевыпуск сертификата по IP идут через него.
  ufw allow 80/tcp comment 'acme'
  ufw --force enable
}

setup_sysctl() {
  log "Включаю сетевую защиту ядра"
  cat > /etc/sysctl.d/99-vpn.conf <<'EOF'
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
EOF
  sysctl --system >/dev/null
}

setup_fail2ban() {
  log "Включаю fail2ban (бан за подбор пароля)"
  cat > /etc/fail2ban/jail.d/sshd.local <<EOF
[sshd]
enabled  = true
backend  = systemd
port     = ${SSH_PORT}
maxretry = 4
findtime = 10m
bantime  = 1h
EOF
  systemctl enable fail2ban
  systemctl restart fail2ban
}

setup_auto_updates() {
  log "Включаю автообновления безопасности"
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
}

# ---------------------------------------------------------------- VLESS + панель 3x-ui
detect_endpoint() {
  [[ -n "$ENDPOINT" ]] && return
  ENDPOINT="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
  [[ -n "$ENDPOINT" ]] || ENDPOINT="$(curl -4fsS --max-time 5 https://ifconfig.me 2>/dev/null || true)"
  [[ -n "$ENDPOINT" ]] || ENDPOINT="$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
  [[ -n "$ENDPOINT" ]] || die "не удалось определить IP сервера, укажи ENDPOINT=..."
}

install_panel() {
  log "Ставлю панель 3x-ui"
  detect_endpoint
  PANEL_USER="$(openssl rand -hex 5)"
  PANEL_PASS="$(openssl rand -base64 48 | tr -dc 'a-zA-Z0-9' | head -c 20)"
  PANEL_PATH="$(openssl rand -hex 9)"
  PANEL_PORT="$(shuf -i 20000-60000 -n 1)"

  local installer
  installer="$(mktemp)"
  curl -fsSL https://raw.githubusercontent.com/MHSanaei/3x-ui/main/install.sh -o "$installer"
  # Установщик 3x-ui без вопросов: логин, пароль, порт и секретный путь задаём сами.
  # XUI_SSL_MODE=ip — установщик сам выпускает сертификат Let's Encrypt на IP-адрес
  # (живёт ~6 дней) и ставит задачу автоматического перевыпуска (acme.sh + cron).
  XUI_NONINTERACTIVE=1 XUI_USERNAME="$PANEL_USER" XUI_PASSWORD="$PANEL_PASS" \
    XUI_PANEL_PORT="$PANEL_PORT" XUI_WEB_BASE_PATH="$PANEL_PATH" \
    XUI_SSL_MODE=ip XUI_SERVER_IP="$ENDPOINT" \
    bash "$installer" ${XUI_VERSION:+"$XUI_VERSION"} </dev/null
  rm -f "$installer"
  [[ -x "$XUI_DIR/x-ui" ]] || die "3x-ui не установился"

  # Перевыпуск сертификата запускает cron — убеждаемся, что он работает.
  systemctl enable --now cron >/dev/null 2>&1 || warn "cron не запущен: сертификат сам не перевыпустится"

  # Открываем панель наружу только если HTTPS-сертификат реально встал.
  # Иначе (например, провайдер закрыл порт 80) прячем панель на сервере, чтобы
  # логин и пароль не ходили по сети открытым текстом.
  local cert
  cert="$("$XUI_DIR/x-ui" setting -getCert true | grep 'cert:' | head -1 | awk -F': ' '{print $2}' | tr -d '[:space:]')"
  if [[ -n "$cert" && -s "$cert" ]]; then
    PANEL_PUBLIC=1
    PANEL_SCHEME=https
    ufw allow "${PANEL_PORT}/tcp" comment '3x-ui panel'
  else
    PANEL_PUBLIC=0
    PANEL_SCHEME=http
    warn "Сертификат на IP не выпустился (проверь, что порт 80 доступен снаружи)."
    warn "Панель оставлена закрытой: заходить можно только через SSH-туннель."
    "$XUI_DIR/x-ui" setting -listenIP 127.0.0.1 >/dev/null
  fi
  systemctl restart x-ui

  API_BASE="${PANEL_SCHEME}://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}"
  local i
  for i in $(seq 1 30); do
    curl -fsSk --max-time 3 -o /dev/null "${API_BASE}/" 2>/dev/null && return 0
    sleep 1
  done
  die "панель не запустилась"
}

# Вызов API панели с токеном (токен кладём в файл, чтобы он не светился в списке процессов).
api() { # api METHOD /путь [аргументы curl]
  local method="$1" path="$2"; shift 2
  # -k: к панели ходим по 127.0.0.1, а сертификат выпущен на внешний IP.
  curl -fsSk --max-time 30 -X "$method" -H @"$API_HDR" -H 'Content-Type: application/json' \
    "${API_BASE}${path}" "$@"
}

generate_reality_keys() {
  REALITY_PRIV=""; REALITY_PUB=""
  local out
  if out="$(api GET /panel/api/server/getNewX25519Cert 2>/dev/null)"; then
    REALITY_PRIV="$(jq -r '.obj.privateKey // empty' <<<"$out")"
    REALITY_PUB="$(jq -r '.obj.publicKey // empty' <<<"$out")"
  fi
  if [[ -z "$REALITY_PRIV" || -z "$REALITY_PUB" ]]; then
    # Запасной путь: сам Xray, который идёт вместе с панелью.
    local xray out2
    xray="$(ls "$XUI_DIR"/bin/xray-linux-* 2>/dev/null | head -1)"
    [[ -x "$xray" ]] || return 1
    out2="$("$xray" x25519)"
    REALITY_PRIV="$(awk '/[Pp]rivate/ {print $NF; exit}' <<<"$out2")"
    REALITY_PUB="$(awk '/[Pp]ublic/ {print $NF; exit}' <<<"$out2")"
  fi
  [[ -n "$REALITY_PRIV" && -n "$REALITY_PUB" ]]
}

manual_inbound_hint() {
  warn "Автоматически создать VLESS не вышло. Панель работает, создай подключение вручную:"
  warn "  Входящие → Добавить: протокол vless, порт ${XRAY_PORT}, безопасность reality,"
  warn "  цель ${REALITY_TARGET}, flow xtls-rprx-vision, fingerprint chrome."
}

create_vless_inbound() {
  log "Создаю VLESS + Reality"
  API_HDR="$(mktemp)"
  chmod 600 "$API_HDR"
  local token
  token="$("$XUI_DIR/x-ui" setting -getApiToken | grep -Eo 'apiToken: .+' | awk '{print $2}')"
  [[ -n "$token" ]] || { manual_inbound_hint; return 0; }
  printf 'Authorization: Bearer %s\n' "$token" > "$API_HDR"

  if ! generate_reality_keys; then rm -f "$API_HDR"; manual_inbound_hint; return 0; fi

  local uuid sid subid sni payload resp
  uuid="$(cat /proc/sys/kernel/random/uuid)"
  sid="$(openssl rand -hex 8)"
  subid="$(openssl rand -hex 8)"
  sni="${REALITY_TARGET%%:*}"

  payload="$(jq -n \
    --argjson port "$XRAY_PORT" --arg uuid "$uuid" --arg email "$CLIENT" --arg subid "$subid" \
    --arg target "$REALITY_TARGET" --arg sni "$sni" --arg priv "$REALITY_PRIV" \
    --arg pub "$REALITY_PUB" --arg sid "$sid" '{
      enable: true, remark: "VLESS-Reality", listen: "", port: $port, protocol: "vless",
      expiryTime: 0, total: 0,
      settings: {
        clients: [{id: $uuid, email: $email, flow: "xtls-rprx-vision", limitIp: 0, totalGB: 0,
                   expiryTime: 0, enable: true, subId: $subid, comment: "", reset: 0}],
        decryption: "none", fallbacks: []
      },
      streamSettings: {
        network: "tcp", security: "reality", externalProxy: [],
        realitySettings: {
          show: false, xver: 0, dest: $target, target: $target, serverNames: [$sni],
          privateKey: $priv, minClientVer: "", maxClientVer: "", maxTimediff: 0, shortIds: [$sid],
          settings: {publicKey: $pub, fingerprint: "chrome", serverName: "", spiderX: "/"}
        },
        tcpSettings: {acceptProxyProtocol: false, header: {type: "none"}}
      },
      sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], metadataOnly: false, routeOnly: false}
    }')"

  if ! resp="$(api POST /panel/api/inbounds/add -d "$payload")" || ! jq -e '.success == true' <<<"$resp" >/dev/null; then
    warn "Ответ панели: ${resp:-нет ответа}"
    rm -f "$API_HDR"
    manual_inbound_hint
    return 0
  fi
  systemctl restart x-ui
  sleep 3

  # Готовую ссылку берём у самой панели; если не вышло, собираем сами.
  VLESS_LINK=""
  local links
  if links="$(api GET /panel/api/inbounds/allLinks 2>/dev/null)"; then
    VLESS_LINK="$(jq -r '.. | strings | select(startswith("vless://"))' <<<"$links" 2>/dev/null | head -1)"
  fi
  # Панель подставляет в ссылку адрес, по которому к ней обратились (у нас 127.0.0.1),
  # поэтому адрес и порт принудительно заменяем на внешние.
  if [[ -n "$VLESS_LINK" ]]; then
    VLESS_LINK="$(sed -E "s#^(vless://[^@]+@)[^/?]+#\1${ENDPOINT}:${XRAY_PORT}#" <<<"$VLESS_LINK")"
  fi
  [[ -n "$VLESS_LINK" ]] || VLESS_LINK="vless://${uuid}@${ENDPOINT}:${XRAY_PORT}?type=tcp&security=reality&pbk=${REALITY_PUB}&fp=chrome&sni=${sni}&sid=${sid}&spx=%2F&flow=xtls-rprx-vision#${CLIENT}"
  rm -f "$API_HDR"

  local i
  for i in $(seq 1 15); do
    [[ "$(ss -ltn "sport = :${XRAY_PORT}")" == *LISTEN* ]] && return 0
    sleep 1
  done
  warn "Порт ${XRAY_PORT} никто не слушает. Проверь: sudo x-ui log"
}

setup_vless() {
  install_panel
  create_vless_inbound
}

summary() {
  apt-get -y purge sshpass >/dev/null 2>&1 || true
  log "Готово"
  cat <<EOF

Что сделано:
  • система обновлена, включены автообновления безопасности
  • вход под root закрыт, заходить теперь так:  ssh ${ADMIN_USER}@${ENDPOINT}
  • файрвол: открыты SSH (${SSH_PORT}), VPN (${XRAY_PORT}), порт 80 для сертификата и панель, остальное закрыто
  • fail2ban банит подбор пароля
  • панель 3x-ui и VLESS + Reality установлены

EOF
  if [[ -n "${VLESS_LINK:-}" ]]; then
    echo "Ссылка для приложения (v2rayNG, Hiddify, Streisand, Happ): "
    echo
    echo "$VLESS_LINK"
    echo
    echo "Или отсканируй QR в приложении:"
    qrencode -t ansiutf8 "$VLESS_LINK"
  fi
  if [[ "${PANEL_PUBLIC:-0}" == 1 ]]; then
    cat <<EOF

Панель (HTTPS, сертификат на IP перевыпускается сам):
  https://${ENDPOINT}:${PANEL_PORT}/${PANEL_PATH}/
EOF
  else
    cat <<EOF

Панель снаружи закрыта (не вышло получить сертификат). На своём компьютере выполни:
  ssh -L ${PANEL_PORT}:127.0.0.1:${PANEL_PORT} ${ADMIN_USER}@${ENDPOINT}
и пока это окно открыто, зайди в браузере:
  http://localhost:${PANEL_PORT}/${PANEL_PATH}/
EOF
  fi
  cat <<EOF
  логин:  ${PANEL_USER}
  пароль: ${PANEL_PASS}
Запиши эти данные сейчас, потом их можно посмотреть командой: sudo x-ui settings
EOF
  if [[ -f /var/run/reboot-required ]]; then warn "Нужна перезагрузка (обновилось ядро): sudo reboot"; fi
  return 0
}

main() {
  preflight
  update_and_install
  ask_admin
  create_admin
  verify_then_lock_root
  setup_firewall
  setup_sysctl
  setup_fail2ban
  setup_auto_updates
  setup_vless
  summary
}

main "$@"
