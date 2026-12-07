#!/usr/bin/env bash
# server_setup.sh — initial secure server setup
# Run: sudo bash server_setup.sh

set -Eeuo pipefail

export LC_ALL=C

SSHD_CONFIG=/etc/ssh/sshd_config
SSHD_BIN=$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)
SSHD_LAST_BACKUP=""
PASSWORD=""
SSH_USER=""
LAST_CREATED_USER=""
REPLY_VALUE=""
SSH_SOCKET_DROPIN=/etc/systemd/system/ssh.socket.d/server_setup.conf

GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YELLOW=$'\033[1;33m'; CYAN=$'\033[0;36m'; NC=$'\033[0m'
info(){ echo "${GREEN}[OK]${NC} $*"; }
warn(){ echo "${YELLOW}[!]${NC} $*" >&2; }
error(){ echo "${RED}[ОШИБКА]${NC} $*" >&2; }
cmd(){ echo "    ${YELLOW}$*${NC}"; }
header(){ echo; echo "${CYAN}=== $* ===${NC}"; }

read_line_or_exit(){
  local prompt="$1" var="$2" default="${3:-}" ans=""
  if ! IFS= read -r -p "$prompt" ans; then
    error "Ввод завершён (EOF). Операция отменена."; return 1
  fi
  printf -v "$var" '%s' "${ans:-$default}"
}

pause(){
  local _=""
  read -r -p "Нажмите Enter, чтобы продолжить... " _ || return 1
}

ask_yes_no(){
  local q="$1" def="${2:-n}" hint ans
  [[ "$def" == y ]] && hint="[Y/n]" || hint="[y/N]"
  while true; do
    if ! read_line_or_exit "$q $hint: " ans "$def"; then return 1; fi
    case "$ans" in
      y|Y|yes|Yes|д|Д|да|Да) return 0;;
      n|N|no|No|н|Н|нет|Нет) return 1;;
      *) error "Ответьте y (да) или n (нет).";;
    esac
  done
}

ask_yn_word(){ if ask_yes_no "$1" "$2"; then REPLY_VALUE=yes; else REPLY_VALUE=no; fi; }

ask_default(){
  local ans=""
  read_line_or_exit "$1 [$2]: " ans "$2" || return 1
  REPLY_VALUE="$ans"
}

ask_int(){
  while true; do
    ask_default "$1" "$2" || return 1
    if [[ "$REPLY_VALUE" =~ ^[0-9]+$ ]]; then
      REPLY_VALUE=$((10#$REPLY_VALUE)); return 0
    fi
    error "Нужно целое неотрицательное число."
  done
}

install_package(){
  local pkg="$1"
  if command -v apt-get >/dev/null; then apt-get update -qq && apt-get install -y "$pkg"
  elif command -v dnf >/dev/null; then dnf install -y "$pkg"
  elif command -v yum >/dev/null; then yum install -y "$pkg"
  elif command -v zypper >/dev/null; then zypper --non-interactive install "$pkg"
  elif command -v pacman >/dev/null; then pacman -Sy --noconfirm "$pkg"
  elif command -v apk >/dev/null; then apk add "$pkg"
  else return 1
  fi
}

ask_password(){
  local p1 p2
  while true; do
    if ! read -r -s -p "Введите пароль: " p1; then echo; error "Ввод завершён."; return 1; fi
    echo
    [[ -n "$p1" ]] || { error "Пароль не может быть пустым."; continue; }
    if [[ ${#p1} -lt 8 ]]; then
      warn "Пароль короче 8 символов."
      ask_yes_no "Всё равно использовать?" n || continue
    fi
    if ! read -r -s -p "Повторите пароль: " p2; then echo; error "Ввод завершён."; return 1; fi
    echo
    [[ "$p1" == "$p2" ]] || { error "Пароли не совпадают."; continue; }
    PASSWORD="$p1"; return 0
  done
}

is_ipv4(){
  local ip="$1" octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r -a octets <<< "$ip"
  for octet in "${octets[@]}"; do ((10#$octet <= 255)) || return 1; done
}

get_server_ip(){
  local ip="" url
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    if command -v curl >/dev/null; then ip=$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]')
    elif command -v wget >/dev/null; then ip=$(wget -4 -qO- --timeout=5 "$url" 2>/dev/null | tr -d '[:space:]')
    fi
    if is_ipv4 "$ip"; then echo "$ip"; return 0; fi
  done
  if command -v ip >/dev/null; then
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++)if($i=="src") {print $(i+1);exit}}')
    if is_ipv4 "$ip"; then echo "$ip"; return 0; fi
  fi
  return 1
}

list_login_users(){
  echo root
  getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 && $7 !~ /(nologin|false|sync|shutdown|halt)$/ {print $1}'
}

ask_ssh_user(){
  local def="${SSH_USER:-${LAST_CREATED_USER:-${SUDO_USER:-root}}}"
  echo "Доступные пользователи: $(list_login_users | tr '\n' ' ')"
  while true; do
    ask_default "Для какого пользователя настраиваем SSH?" "$def" || return 1
    if id "${REPLY_VALUE}" >/dev/null 2>&1; then SSH_USER="$REPLY_VALUE"; return 0; fi
    error "Пользователь '$REPLY_VALUE' не найден."
  done
}

detect_sudo_group(){
  getent group sudo >/dev/null 2>&1 && { echo sudo; return; }
  getent group wheel >/dev/null 2>&1 && { echo wheel; return; }
}

sshd_backup(){
  local b="${SSHD_CONFIG}.bak.$(date +%Y%m%d-%H%M%S)-$$"
  if cp -p "$SSHD_CONFIG" "$b"; then SSHD_LAST_BACKUP="$b"
  else error "Не удалось создать резервную копию."; return 1
  fi
}

sshd_set(){
  local key="$1"; shift
  local tmp err
  [[ -f "$SSHD_CONFIG" ]] || { error "Не найден $SSHD_CONFIG."; return 1; }
  tmp=$(mktemp) || return 1
  {
    for v in "$@"; do echo "$key $v"; done
    awk -v key="$key" '
      tolower($1)=="match" {inmatch=1}
      !inmatch && tolower($1)==tolower(key) {print "#" $0; next}
      {print}
    ' "$SSHD_CONFIG"
  } > "$tmp"

  if [[ -x "$SSHD_BIN" ]]; then
    mkdir -p /run/sshd 2>/dev/null
    if ! err=$("$SSHD_BIN" -t -f "$tmp" 2>&1); then
      error "Проверка sshd не пройдена; файл не изменён:"; echo "$err" >&2
      rm -f "$tmp"; return 1
    fi
  fi
  sshd_backup || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$SSHD_CONFIG"; rm -f "$tmp"
  info "В $SSHD_CONFIG записано: $key $*"
}

sshd_effective(){
  local key="$(tr '[:upper:]' '[:lower:]' <<< "$1")"
  [[ -x "$SSHD_BIN" ]] && "$SSHD_BIN" -T 2>/dev/null | awk -v k="$key" '$1==k {print $2;exit}'
}

restart_sshd(){
  local svc
  for svc in ssh sshd; do
    if systemctl cat "$svc.service" >/dev/null 2>&1; then
      if systemctl restart "$svc"; then return 0; fi
      error "Не удалось перезапустить $svc.service"; return 1
    fi
  done
  if command -v service >/dev/null; then service ssh restart 2>/dev/null || service sshd restart; return $?; fi
  return 1
}

current_ssh_ports(){
  local p=""
  p=$("$SSHD_BIN" -T 2>/dev/null | awk '$1=="port" {print $2}' | sort -un | tr '\n' ' ')
  p="${p% }"
  echo "${p:-22}"
}

port_listening(){
  command -v ss >/dev/null 2>&1 || return 0
  ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "(^|[[:space:]])([^ ]*:)?$1$"
}

port_in_use(){
  local p="$1"
  [[ " $(current_ssh_ports) " == *" $p "* ]] && return 1
  command -v ss >/dev/null 2>&1 || return 1
  ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "(^|:)${p}$"
}

ssh_socket_listen(){
  local p
  if systemctl is-enabled ssh.socket >/dev/null 2>&1 || systemctl is-active ssh.socket >/dev/null 2>&1; then
    mkdir -p "$(dirname "$SSH_SOCKET_DROPIN")"
    {
      echo '[Socket]'; echo 'ListenStream='
      for p in "$@"; do echo "ListenStream=0.0.0.0:$p"; echo "ListenStream=[$::]:$p" 2>/dev/null || true; done
    } > "$SSH_SOCKET_DROPIN"
    sed -i 's/\[$::\]/[::]/g' "$SSH_SOCKET_DROPIN"
    systemctl daemon-reload
    systemctl restart ssh.socket || return 1
  fi
}

ssh_rollback(){
  local backup="$1"
  warn "Возвращаю прежние настройки SSH..."
  [[ -n "$backup" && -f "$backup" ]] && cat "$backup" > "$SSHD_CONFIG"
  rm -f "$SSH_SOCKET_DROPIN"
  systemctl daemon-reload 2>/dev/null || true
  systemctl restart ssh.socket 2>/dev/null || true
  restart_sshd >/dev/null 2>&1 || true
}

apply_ssh_ports(){
  local p backup
  sshd_set Port "$@" || return 1
  backup="$SSHD_LAST_BACKUP"
  ssh_socket_listen "$@" || { ssh_rollback "$backup"; return 1; }
  restart_sshd || { ssh_rollback "$backup"; return 1; }
  sleep 1
  for p in "$@"; do
    if ! port_listening "$p"; then
      error "Порт $p не слушается после применения конфигурации."
      ssh_rollback "$backup"; return 1
    fi
  done
}

fw_open_port(){
  local port="$1"
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then ufw allow "${port}/tcp" >/dev/null; fi
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null && firewall-cmd --reload >/dev/null
  fi
}

fw_close_port(){
  local port="$1"
  if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
  fi
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --remove-port="${port}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
}

selinux_allow_port(){
  local port="$1"
  if command -v getenforce >/dev/null && [[ "$(getenforce)" == Enforcing ]] && command -v semanage >/dev/null; then
    semanage port -a -t ssh_port_t -p tcp "$port" 2>/dev/null || semanage port -m -t ssh_port_t -p tcp "$port" 2>/dev/null
  fi
}

ssh_enable_port(){
  local new="$1" cur
  local -a ports
  cur=$(current_ssh_ports)
  [[ " $cur " == *" $new "* ]] && { info "SSH уже слушает порт $new."; return 0; }
  fw_open_port "$new"; selinux_allow_port "$new"
  read -r -a ports <<< "$cur $new"
  apply_ssh_ports "${ports[@]}"
}

change_root_password(){
  header "Смена пароля root"
  ask_password || return 1
  if printf 'root:%s\n' "$PASSWORD" | chpasswd; then info "Пароль root изменён."; else error "Не удалось изменить пароль root."; fi
  PASSWORD=""
}

create_sudo_user(){
  header "Создание пользователя с правами sudo"
  local sudo_group="$(detect_sudo_group)" username password_saved=0
  [[ -n "$sudo_group" ]] || { error "Группа sudo/wheel не найдена."; return 1; }
  while true; do
    read_line_or_exit "Имя нового пользователя: " username "" || return 1
    [[ "$username" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] && break
    error "Допустимы строчные латинские буквы, цифры, '_' и '-'."
  done
  if id "$username" >/dev/null 2>&1; then
    if ask_yes_no "Добавить существующего пользователя в $sudo_group?" n; then
      if usermod -aG "$sudo_group" "$username"; then info "Пользователь добавлен в $sudo_group."; LAST_CREATED_USER="$username"; else error "Не удалось добавить в группу."; fi
    fi
    return 0
  fi
  ask_password || return 1
  if useradd -m -s /bin/bash "$username"; then
    if printf '%s:%s\n' "$username" "$PASSWORD" | chpasswd; then password_saved=1; else error "Пользователь создан, но пароль установить не удалось."; fi
    if usermod -aG "$sudo_group" "$username"; then
      LAST_CREATED_USER="$username"
      if ((password_saved)); then info "Пользователь '$username' создан, пароль установлен, права sudo выданы."; else warn "Проверьте пароль пользователя вручную."; fi
    else error "Пользователь создан, но не удалось добавить в $sudo_group."; fi
  else error "Не удалось создать пользователя '$username'."
  fi
  PASSWORD=""
}

validate_pubkeys(){
  local f="$1"
  [[ -s "$f" ]] || return 1
  if command -v ssh-keygen >/dev/null; then ssh-keygen -l -f "$f" >/dev/null 2>&1
  else awk '($1 ~ /^ssh-ed25519$/ || $1 ~ /^ssh-rsa$/ || $1 ~ /^ecdsa-sha2-/ || $1 ~ /^sk-/) {ok=1} END{exit !ok}' "$f"
  fi
}

ssh_step_local_keys(){
  header "Шаг 1. Выпуск SSH-ключей"
  echo "Выполните на своём ПК:"; cmd 'ssh-keygen -t ed25519 -C "Administrative Server"'; echo
  cmd 'cat ~/.ssh/id_ed25519.pub'; cmd 'type %USERPROFILE%\.ssh\id_ed25519.pub'
  warn "Отправляйте только файл с расширением .pub."
}

ssh_step_server_key(){
  header "Шаг 2. Добавление публичного ключа"
  ask_yes_no "Вы создали ключи на своём ПК?" n || { ssh_step_local_keys; return 0; }
  ask_ssh_user || return 1
  local user="$SSH_USER" home group ssh_dir auth
  home=$(getent passwd "$user" | cut -d: -f6); group=$(id -gn "$user")
  ssh_dir="$home/.ssh"; auth="$ssh_dir/authorized_keys"
  if ! command -v nano >/dev/null; then
    install_package nano || { error "nano установить не удалось."; return 1; }
  fi
  mkdir -p "$ssh_dir" || return 1
  chmod 700 "$ssh_dir"
  touch "$auth" || return 1
  chmod 600 "$auth"
  chown -R "$user:$group" "$ssh_dir"
  echo "Вставьте ПУБЛИЧНЫЙ ключ в nano. Ctrl+O — сохранить, Ctrl+X — выйти."
  pause || return 1
  nano "$auth" || return 1
  chown "$user:$group" "$auth"; chmod 600 "$auth"
  validate_pubkeys "$auth" || { error "В authorized_keys нет корректного публичного ключа."; return 1; }
  info "Ключ для $user проверен."

  if [[ "$user" == root ]] && ask_yes_no "Запретить root вход по паролю?" y; then
    local old_eff="$(sshd_effective permitrootlogin)" backup=""
    if sshd_set PermitRootLogin prohibit-password; then
      backup="$SSHD_LAST_BACKUP"
      if restart_sshd; then
        local eff="$(sshd_effective permitrootlogin)"
        [[ -z "$eff" || "$eff" == prohibit-password || "$eff" == without-password ]] && info "Root доступен только по ключу." || warn "Проверьте effective-настройку: $eff"
      else
        [[ -n "$backup" ]] && cat "$backup" > "$SSHD_CONFIG"
        restart_sshd >/dev/null 2>&1 || true
        warn "Настройка PermitRootLogin откачена из-за сбоя перезапуска."
      fi
    fi
  fi
}

ssh_status(){
  header "Текущее состояние SSH"
  echo "Порты sshd: $(current_ssh_ports)"
  if command -v ss >/dev/null; then echo "Фактически слушают TCP:"; ss -tlnH 2>/dev/null | awk '{print $4}' | sort -u; fi
  echo "PermitRootLogin: $(sshd_effective permitrootlogin || echo —)"
  [[ -f "$SSH_SOCKET_DROPIN" ]] && echo "Drop-in ssh.socket: есть" || echo "Drop-in ssh.socket: нет"
}

show_menu(){
  echo; echo "${CYAN}=== Настройка сервера ===${NC}"
  echo "  1) Сменить пароль root"; echo "  2) Создать пользователя с sudo"
  echo "  3) Показать состояние SSH"; echo "  4) Добавить SSH-порт"; echo "  0) Выход"
}

main(){
  [[ $EUID -eq 0 ]] || { error "Запускайте через sudo или от root."; exit 1; }
  local choice port
  while true; do
    show_menu
    if ! read_line_or_exit "Выберите пункт: " choice ""; then exit 1; fi
    case "$choice" in
      1) change_root_password;;
      2) create_sudo_user;;
      3) ssh_status;;
      4)
        read_line_or_exit "Введите новый порт (1024-65535): " port ""
        if [[ "$port" =~ ^[0-9]+$ ]] && ((10#$port>=1024 && 10#$port<=65535)); then
          ssh_enable_port "$((10#$port))"
        else error "Некорректный порт."
        fi;;
      0) echo "Выход."; exit 0;;
      *) error "Неверный пункт.";;
    esac
  done
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"
