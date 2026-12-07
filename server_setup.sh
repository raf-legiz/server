#!/usr/bin/env bash
#
# server_setup.sh — меню для первоначальной настройки сервера
#
#   1) Сменить пароль root
#   2) Создать пользователя с правами sudo
#   3) Настройка SSH
#        Шаг 1. Как выпустить ключи на своём ПК (инструкция)
#        Шаг 2. Добавить публичный ключ на сервер
#        Шаг 3. Собрать блок для файла config (на ПК) и настроить порт
#        Шаг 4. Закрыть старый порт 22 (после проверки входа)
#        Статус. Показать текущее состояние SSH
#   0) Выход
#
# Запуск: sudo bash server_setup.sh

set -u

# ---------- Цвета ----------
GREEN=$'\033[0;32m'
RED=$'\033[0;31m'
YELLOW=$'\033[1;33m'
CYAN=$'\033[0;36m'
NC=$'\033[0m'

info()   { echo "${GREEN}[OK]${NC} $*"; }
warn()   { echo "${YELLOW}[!]${NC} $*"; }
error()  { echo "${RED}[ОШИБКА]${NC} $*" >&2; }
cmd()    { echo "    ${YELLOW}$*${NC}"; }
header() { echo; echo "${CYAN}=== $* ===${NC}"; }

# ---------- Глобальные переменные ----------
SSHD_CONFIG="/etc/ssh/sshd_config"
SSHD_BIN="$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)"
SSHD_LAST_BACKUP=""
LAST_CREATED_USER=""   # последний созданный в этой сессии пользователь
SSH_USER=""            # пользователь, для которого настраиваем SSH
PASSWORD=""
REPLY_VALUE=""
SSH_SOCKET_DROPIN="/etc/systemd/system/ssh.socket.d/server_setup.conf"

# =====================================================================
#                         ОБЩИЕ ФУНКЦИИ
# =====================================================================

pause() { local _; read -r -p "Нажмите Enter, чтобы продолжить... " _; }

# ask_yes_no "Вопрос" [y|n]  -> код 0, если ответ «да»
ask_yes_no() {
    local q="$1" def="${2:-n}" hint ans
    if [[ "$def" == "y" ]]; then hint="[Y/n]"; else hint="[y/N]"; fi
    while true; do
        read -r -p "$q $hint: " ans
        ans="${ans:-$def}"
        case "$ans" in
            y|Y|yes|Yes|д|Д|да|Да) return 0 ;;
            n|N|no|No|н|Н|нет|Нет) return 1 ;;
            *) error "Ответьте y (да) или n (нет)." ;;
        esac
    done
}

# ask_yn_word "Вопрос" y|n  -> REPLY_VALUE = yes | no
ask_yn_word() {
    if ask_yes_no "$1" "$2"; then REPLY_VALUE="yes"; else REPLY_VALUE="no"; fi
}

# ask_default "Вопрос" "по_умолчанию"  -> REPLY_VALUE
ask_default() {
    local ans
    read -r -p "$1 [$2]: " ans
    REPLY_VALUE="${ans:-$2}"
}

# ask_int "Вопрос" "по_умолчанию"  -> REPLY_VALUE (целое число >= 0)
ask_int() {
    while true; do
        ask_default "$1" "$2"
        if [[ "$REPLY_VALUE" =~ ^[0-9]+$ ]]; then
            REPLY_VALUE=$((10#$REPLY_VALUE))
            return 0
        fi
        error "Нужно целое число (0 или больше)."
    done
}

install_package() {
    local pkg="$1"
    if   command -v apt-get >/dev/null 2>&1; then apt-get update -qq && apt-get install -y "$pkg"
    elif command -v dnf     >/dev/null 2>&1; then dnf install -y "$pkg"
    elif command -v yum     >/dev/null 2>&1; then yum install -y "$pkg"
    elif command -v zypper  >/dev/null 2>&1; then zypper --non-interactive install "$pkg"
    elif command -v pacman  >/dev/null 2>&1; then pacman -Sy --noconfirm "$pkg"
    elif command -v apk     >/dev/null 2>&1; then apk add "$pkg"
    else return 1
    fi
}

# Определяем группу с правами sudo: Debian/Ubuntu -> sudo, RHEL-семейство -> wheel
detect_sudo_group() {
    if   getent group sudo  >/dev/null 2>&1; then echo "sudo"
    elif getent group wheel >/dev/null 2>&1; then echo "wheel"
    else echo ""
    fi
}

# Запрос пароля с подтверждением -> PASSWORD
ask_password() {
    local p1 p2
    while true; do
        read -r -s -p "Введите пароль: " p1; echo
        if [[ -z "$p1" ]]; then
            error "Пароль не может быть пустым."
            continue
        fi
        if [[ ${#p1} -lt 8 ]]; then
            warn "Пароль короче 8 символов — лучше использовать более длинный."
            ask_yes_no "Всё равно использовать?" n || continue
        fi
        read -r -s -p "Повторите пароль: " p2; echo
        if [[ "$p1" != "$p2" ]]; then
            error "Пароли не совпадают, попробуйте ещё раз."
            continue
        fi
        PASSWORD="$p1"
        return 0
    done
}

is_ipv4() { [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

# Внешний IPv4 сервера (запасной вариант — адрес основного интерфейса)
get_server_ip() {
    local ip="" url
    for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
        if command -v curl >/dev/null 2>&1; then
            ip=$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]')
        elif command -v wget >/dev/null 2>&1; then
            ip=$(wget -4 -qO- --timeout=5 "$url" 2>/dev/null | tr -d '[:space:]')
        fi
        if is_ipv4 "$ip"; then echo "$ip"; return 0; fi
    done
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    if is_ipv4 "$ip"; then echo "$ip"; return 0; fi
    return 1
}

list_login_users() {
    echo root
    getent passwd | awk -F: '$3 >= 1000 && $3 < 60000 && $7 !~ /(nologin|false|sync|shutdown|halt)$/ {print $1}'
}

# Выбор пользователя для SSH -> SSH_USER
ask_ssh_user() {
    local def="${SSH_USER:-${LAST_CREATED_USER:-${SUDO_USER:-root}}}"
    echo "Доступные пользователи: $(list_login_users | tr '\n' ' ')"
    while true; do
        ask_default "Для какого пользователя настраиваем подключение?" "$def"
        if id "$REPLY_VALUE" >/dev/null 2>&1; then
            SSH_USER="$REPLY_VALUE"
            return 0
        fi
        error "Пользователь '$REPLY_VALUE' не найден."
    done
}

# =====================================================================
#                 РАБОТА С sshd_config, ПОРТАМИ, ФАЙРВОЛОМ
# =====================================================================

sshd_backup() {
    local b="${SSHD_CONFIG}.bak.$(date +%Y%m%d-%H%M%S)"
    if cp -p "$SSHD_CONFIG" "$b"; then
        SSHD_LAST_BACKUP="$b"
    else
        error "Не удалось создать резервную копию $SSHD_CONFIG — изменение отменено."
        return 1
    fi
}

# sshd_set Ключ Значение [Значение ...]
# Кладёт параметр в НАЧАЛО sshd_config. sshd использует первое найденное значение,
# поэтому так параметр сильнее, чем настройки из sshd_config.d/*.conf,
# и гарантированно не попадает внутрь блока Match.
# Старые строки этого параметра закомментируются. Перед записью конфиг проверяется (sshd -t).
sshd_set() {
    local key="$1"; shift
    local tmp v err

    if [[ ! -f "$SSHD_CONFIG" ]]; then
        error "Не найден $SSHD_CONFIG (установлен ли openssh-server?)"
        return 1
    fi

    tmp=$(mktemp) || return 1
    {
        for v in "$@"; do echo "$key $v"; done
        awk -v key="$key" '
            tolower($1) == "match" { inmatch = 1 }
            !inmatch && tolower($1) == tolower(key) { print "#" $0; next }
            { print }
        ' "$SSHD_CONFIG"
    } > "$tmp"

    if [[ -x "$SSHD_BIN" ]]; then
        mkdir -p /run/sshd 2>/dev/null
        if ! err=$("$SSHD_BIN" -t -f "$tmp" 2>&1); then
            error "Проверка конфигурации sshd не пройдена, файл НЕ изменён:"
            echo "$err" >&2
            rm -f "$tmp"
            return 1
        fi
    fi

    sshd_backup || { rm -f "$tmp"; return 1; }
    cat "$tmp" > "$SSHD_CONFIG"
    rm -f "$tmp"
    info "В $SSHD_CONFIG записано: $key $* (резервная копия: ${SSHD_LAST_BACKUP:-нет})"
}

# Фактическое значение параметра, которое видит sshd
sshd_effective() {
    local key
    key=$(echo "$1" | tr '[:upper:]' '[:lower:]')
    "$SSHD_BIN" -T 2>/dev/null | awk -v k="$key" '$1 == k {print $2; exit}'
}

restart_sshd() {
    local svc
    for svc in ssh sshd; do
        if systemctl cat "${svc}.service" >/dev/null 2>&1; then
            if systemctl restart "$svc"; then return 0; fi
            error "Не удалось перезапустить службу $svc"
            return 1
        fi
    done
    if command -v service >/dev/null 2>&1; then
        service ssh restart 2>/dev/null || service sshd restart
        return $?
    fi
    error "Не удалось определить службу SSH."
    return 1
}

# Порты, которые сейчас настроены в sshd (через пробел)
current_ssh_ports() {
    local p
    p=$("$SSHD_BIN" -T 2>/dev/null | awk '$1 == "port" {print $2}' | sort -un | tr '\n' ' ')
    p="${p% }"
    echo "${p:-22}"
}

port_listening() {
    command -v ss >/dev/null 2>&1 || return 0
    ss -tln 2>/dev/null | awk 'NR > 1 {print $4}' | grep -Eq "[:.]$1$"
}

# Порт занят другой программой (порты самого sshd не считаются)
port_in_use() {
    local p="$1"
    [[ " $(current_ssh_ports) " == *" $p "* ]] && return 1
    command -v ss >/dev/null 2>&1 || return 1
    ss -tln 2>/dev/null | awk 'NR > 1 {print $4}' | grep -Eq "[:.]${p}$"
}

gen_port() {
    local p
    while true; do
        p=$(shuf -i 10000-65535 -n 1 2>/dev/null || echo $(( (RANDOM * 32768 + RANDOM) % 55536 + 10000 )))
        if ! port_in_use "$p"; then echo "$p"; return 0; fi
    done
}

fw_open_port() {
    local port="$1"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${port}/tcp" >/dev/null && info "ufw: порт ${port}/tcp открыт."
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null \
            && firewall-cmd --reload >/dev/null \
            && info "firewalld: порт ${port}/tcp открыт."
    fi
}

fw_close_port() {
    local port="$1"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw delete allow "${port}/tcp" >/dev/null 2>&1
        [[ "$port" == "22" ]] && ufw delete allow OpenSSH >/dev/null 2>&1
        info "ufw: правила для порта ${port} удалены (если были)."
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --remove-port="${port}/tcp" >/dev/null 2>&1
        [[ "$port" == "22" ]] && firewall-cmd --permanent --remove-service=ssh >/dev/null 2>&1
        firewall-cmd --reload >/dev/null 2>&1
        info "firewalld: правила для порта ${port} удалены (если были)."
    fi
}

selinux_allow_port() {
    local port="$1"
    if command -v getenforce >/dev/null 2>&1 && [[ "$(getenforce)" == "Enforcing" ]]; then
        if command -v semanage >/dev/null 2>&1; then
            semanage port -a -t ssh_port_t -p tcp "$port" 2>/dev/null \
                || semanage port -m -t ssh_port_t -p tcp "$port" 2>/dev/null
            info "SELinux: порт $port разрешён для SSH."
        else
            warn "Включён SELinux, но нет утилиты semanage. Установите policycoreutils-python-utils и выполните:"
            cmd "semanage port -a -t ssh_port_t -p tcp $port"
        fi
    fi
}

# Ubuntu 22.10+/24.04 запускают sshd через ssh.socket и игнорируют Port из sshd_config.
# Тогда порты нужно задавать в systemd-сокете.
ssh_socket_listen() {
    local p
    if systemctl is-enabled ssh.socket >/dev/null 2>&1 || systemctl is-active ssh.socket >/dev/null 2>&1; then
        mkdir -p "$(dirname "$SSH_SOCKET_DROPIN")"
        {
            echo "[Socket]"
            echo "ListenStream="
            for p in "$@"; do
                echo "ListenStream=0.0.0.0:${p}"
                echo "ListenStream=[::]:${p}"
            done
        } > "$SSH_SOCKET_DROPIN"
        systemctl daemon-reload
        systemctl restart ssh.socket
    fi
}

ssh_rollback() {
    local backup="$1"
    warn "Возвращаю прежние настройки SSH..."
    if [[ -n "$backup" && -f "$backup" ]]; then cat "$backup" > "$SSHD_CONFIG"; fi
    rm -f "$SSH_SOCKET_DROPIN"
    systemctl daemon-reload 2>/dev/null
    systemctl restart ssh.socket 2>/dev/null
    restart_sshd
}

# apply_ssh_ports ПОРТ [ПОРТ ...] — sshd будет слушать ровно эти порты
apply_ssh_ports() {
    local p
    sshd_set Port "$@" || return 1
    local backup="$SSHD_LAST_BACKUP"

    ssh_socket_listen "$@"
    if ! restart_sshd; then
        ssh_rollback "$backup"
        return 1
    fi
    sleep 1
    for p in "$@"; do
        if ! port_listening "$p"; then
            error "sshd не слушает порт $p."
            ssh_rollback "$backup"
            return 1
        fi
    done
    return 0
}

# Добавляет новый порт, оставляя старый открытым (чтобы не потерять доступ при ошибке)
ssh_enable_port() {
    local new="$1" cur
    local -a ports
    cur=$(current_ssh_ports)
    if [[ " $cur " == *" $new "* ]]; then
        info "SSH уже слушает порт $new."
        return 0
    fi
    echo "Сейчас SSH слушает порт(ы): $cur. Добавляю порт $new, старый пока оставляю — на случай ошибки."
    fw_open_port "$new"
    selinux_allow_port "$new"
    read -ra ports <<< "$cur $new"
    if apply_ssh_ports "${ports[@]}"; then
        info "SSH теперь слушает порты: $(current_ssh_ports)"
        warn "Если у вашего хостинга есть внешний файрвол (в панели провайдера) — откройте в нём порт $new."
        warn "НЕ закрывайте текущую сессию! Откройте НОВОЕ окно и проверьте вход по новому порту."
        echo "Когда вход заработает — закройте старый порт: SSH → «Шаг 4»."
        return 0
    fi
    return 1
}

# =====================================================================
#                 1. СМЕНА ПАРОЛЯ ROOT
# =====================================================================

change_root_password() {
    header "Смена пароля пользователя root"
    ask_password
    if echo "root:${PASSWORD}" | chpasswd; then
        info "Пароль root успешно изменён."
    else
        error "Не удалось изменить пароль root."
    fi
    PASSWORD=""
}

# =====================================================================
#                 2. СОЗДАНИЕ ПОЛЬЗОВАТЕЛЯ С SUDO
# =====================================================================

create_sudo_user() {
    header "Создание пользователя с правами sudo"

    local sudo_group
    sudo_group=$(detect_sudo_group)
    if [[ -z "$sudo_group" ]]; then
        error "Не найдена группа sudo/wheel. Установите sudo: apt install sudo  или  dnf install sudo"
        return 1
    fi

    local username
    while true; do
        read -r -p "Имя нового пользователя: " username
        if [[ -z "$username" ]]; then
            error "Имя не может быть пустым."
        elif ! [[ "$username" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
            error "Недопустимое имя. Используйте строчные латинские буквы, цифры, '_' и '-' (начинать с буквы или '_')."
        else
            break
        fi
    done

    if id "$username" >/dev/null 2>&1; then
        warn "Пользователь '$username' уже существует."
        if ask_yes_no "Добавить его в группу $sudo_group?" n; then
            if usermod -aG "$sudo_group" "$username"; then
                info "Пользователь '$username' добавлен в группу $sudo_group."
                LAST_CREATED_USER="$username"
            else
                error "Не удалось добавить в группу."
            fi
        fi
        return 0
    fi

    ask_password

    if useradd -m -s /bin/bash "$username"; then
        echo "${username}:${PASSWORD}" | chpasswd
        usermod -aG "$sudo_group" "$username"
        LAST_CREATED_USER="$username"
        info "Пользователь '$username' создан и добавлен в группу $sudo_group."
        echo "    Проверка: su - $username  →  sudo whoami  (должно вывести root)"
        echo "    Дальше можно настроить вход по SSH-ключу: пункт меню «Настройка SSH»."
    else
        error "Не удалось создать пользователя '$username'."
    fi
    PASSWORD=""
}

# =====================================================================
#                 3. НАСТРОЙКА SSH
# =====================================================================

# ---------- Шаг 1: инструкция для ПК ----------
ssh_step_local_keys() {
    header "Шаг 1. Выпуск SSH-ключей на вашем ПК"
    echo "Это делается у себя на компьютере, а не на сервере."
    echo
    echo "1) Откройте PowerShell (Windows) или Терминал (macOS/Linux) и выполните:"
    cmd 'ssh-keygen -t ed25519 -C "Administrative Server"'
    echo "   На вопрос об имени файла нажмите Enter. Парольную фразу (passphrase) лучше задать:"
    echo "   она защитит ключ, даже если файл попадёт не в те руки."
    echo
    echo "2) Выведите на экран ПУБЛИЧНЫЙ ключ и скопируйте его целиком"
    echo "   (одна строка, начинается с ssh-ed25519):"
    cmd 'cat ~/.ssh/id_ed25519.pub'
    echo "   В обычной командной строке Windows (cmd) вместо cat:"
    cmd 'type %USERPROFILE%\.ssh\id_ed25519.pub'
    echo
    warn "Файл с расширением .pub — публичный, его можно передавать."
    warn "Файл БЕЗ .pub — это приватный ключ. Никому его не отправляйте и не вставляйте на сервер."
}

validate_pubkeys() {
    local f="$1"
    [[ -s "$f" ]] || return 1
    if command -v ssh-keygen >/dev/null 2>&1; then
        ssh-keygen -l -f "$f" >/dev/null 2>&1
    else
        grep -Eq '^(ssh-(ed25519|rsa)|ecdsa-sha2-|sk-)' "$f"
    fi
}

# ---------- Шаг 2: добавление ключа на сервер ----------
ssh_step_server_key() {
    header "Шаг 2. Добавление публичного ключа на сервер"

    if ! ask_yes_no "Вы уже создали у себя на ПК приватный и публичный ключ?" n; then
        warn "Сначала выпустите ключи на своём ПК. Вот как это сделать:"
        ssh_step_local_keys
        return 0
    fi

    ask_ssh_user
    local user="$SSH_USER" home group ssh_dir auth
    home=$(getent passwd "$user" | cut -d: -f6)
    group=$(id -gn "$user")
    ssh_dir="$home/.ssh"
    auth="$ssh_dir/authorized_keys"

    if ! command -v nano >/dev/null 2>&1; then
        warn "Редактор nano не установлен — сейчас установим его."
        if install_package nano && command -v nano >/dev/null 2>&1; then
            info "nano установлен."
        else
            error "Не удалось установить nano. Установите его вручную и повторите шаг."
            return 1
        fi
    fi

    mkdir -p "$ssh_dir" && chmod 700 "$ssh_dir"
    touch "$auth" && chmod 600 "$auth"
    chown -R "$user:$group" "$ssh_dir"
    info "Папка $ssh_dir создана (права 700), файл authorized_keys готов (права 600)."

    echo
    echo "Сейчас откроется редактор nano. Вставьте в него ваш ПУБЛИЧНЫЙ ключ одной строкой:"
    echo "  • вставка: правая кнопка мыши или Shift+Insert"
    echo "  • сохранить: Ctrl+O, затем Enter;  выйти: Ctrl+X"
    pause
    nano "$auth"

    chown "$user:$group" "$auth"
    chmod 600 "$auth"

    if validate_pubkeys "$auth"; then
        info "Ключ найден и выглядит корректно:"
        if command -v ssh-keygen >/dev/null 2>&1; then ssh-keygen -l -f "$auth" | sed 's/^/    /'; fi
    else
        error "В файле нет корректного публичного ключа. Повторите шаг и вставьте ключ целиком (строка ssh-ed25519 AAAA...)."
        return 1
    fi

    # Для root: после добавления ключа запрещаем вход по паролю
    if [[ "$user" == "root" ]]; then
        echo
        echo "Подключение идёт через root. Рекомендуется запретить вход root по ПАРОЛЮ"
        echo "(останется только вход по ключу):"
        cmd "PermitRootLogin prohibit-password"
        warn "Соглашайтесь, только если уверены, что вставили свой ключ. Текущее окно не закрывайте."
        if ask_yes_no "Установить PermitRootLogin prohibit-password?" y; then
            if sshd_set PermitRootLogin prohibit-password && restart_sshd; then
                local eff
                eff=$(sshd_effective permitrootlogin)
                if [[ -z "$eff" || "$eff" == "prohibit-password" || "$eff" == "without-password" ]]; then
                    info "Готово: root больше не может входить по паролю, только по ключу."
                else
                    warn "sshd видит значение '$eff' — параметр, вероятно, переопределён в другом файле."
                    warn "Проверьте: grep -ri permitrootlogin /etc/ssh/"
                fi
            fi
        fi
    fi

    echo
    info "Ключ добавлен для пользователя '$user'."
    echo "Дальше — «Шаг 3»: соберём блок для файла config на вашем ПК."
}

# ---------- Шаг 3: блок для файла config ----------
ssh_step_config() {
    header "Шаг 3. Блок для файла config на вашем ПК"
    echo "Отвечайте на вопросы. Enter — принять значение по умолчанию в [скобках]."
    echo

    # 1. Host
    local host
    while true; do
        ask_default "1) Как назвать это подключение? (потом входить будете командой: ssh ИМЯ)" "vps_server"
        host="$REPLY_VALUE"
        [[ "$host" =~ ^[A-Za-z0-9._-]+$ ]] && break
        error "Допустимы латинские буквы, цифры, '.', '_' и '-' без пробелов."
    done

    # 2. HostName (IPv4 определяем сами)
    echo
    echo "Определяю IPv4-адрес сервера..."
    local ip ans
    ip=$(get_server_ip) || ip=""
    if [[ -n "$ip" ]]; then info "Найден IPv4: $ip"; else warn "Автоматически определить IPv4 не удалось."; fi
    while true; do
        read -r -p "2) IP-адрес сервера${ip:+ [$ip]}: " ans
        ans="${ans:-$ip}"
        if is_ipv4 "$ans"; then ip="$ans"; break; fi
        error "Это не похоже на IPv4-адрес."
    done

    # 3. StrictHostKeyChecking
    echo
    echo "3) Проверка «отпечатка» сервера (StrictHostKeyChecking)."
    echo "   При первом подключении SSH запоминает отпечаток сервера и при каждом следующем"
    echo "   сверяет его. Так вас не смогут незаметно подключить к поддельному серверу."
    echo "     1 — accept-new: новый сервер принимается сам, но если отпечаток ИЗМЕНИТСЯ,"
    echo "                     SSH откажет в подключении (рекомендуется)"
    echo "     2 — ask:        спрашивать подтверждение при каждом новом сервере"
    echo "     3 — no:         не проверять вообще (удобно, но небезопасно)"
    local strict
    read -r -p "   Ваш выбор [1]: " ans
    case "${ans:-1}" in
        2) strict="ask" ;;
        3) strict="no" ;;
        *) strict="accept-new" ;;
    esac

    # 4. User
    echo
    echo "4) Пользователь, под которым вы будете подключаться."
    ask_ssh_user
    local user="$SSH_USER" uhome
    uhome=$(getent passwd "$user" | cut -d: -f6)
    if ! validate_pubkeys "$uhome/.ssh/authorized_keys"; then
        warn "У пользователя '$user' ещё нет ключа в authorized_keys. Не забудьте выполнить «Шаг 2»."
    fi

    # 5. IdentityFile
    echo
    echo "5) Имя файла ключа на вашем ПК."
    echo "   Сейчас ключ называется id_ed25519. Можно дать ему своё имя, например vps_server_key —"
    echo "   тогда он не перепутается с другими вашими ключами. Я покажу команду переименования."
    local key
    while true; do
        ask_default "   Как назовём ключ?" "id_ed25519"
        key="$REPLY_VALUE"
        [[ "$key" =~ ^[A-Za-z0-9._-]+$ ]] && break
        error "Допустимы латинские буквы, цифры, '.', '_' и '-' без пробелов."
    done

    # 6. Дополнительные параметры
    echo
    echo "6) Дополнительные параметры."
    echo
    echo "   IdentitiesOnly — использовать ТОЛЬКО указанный выше ключ, не перебирая остальные"
    echo "   (иначе при множестве ключей сервер может отказать из-за слишком большого числа попыток)."
    ask_yn_word "   Включить IdentitiesOnly? (рекомендуется)" y
    local idonly="$REPLY_VALUE"

    echo
    echo "   AddKeysToAgent — после первого ввода парольной фразы ключ запоминается в ssh-agent,"
    echo "   и вводить её при каждом подключении не нужно."
    ask_yn_word "   Включить AddKeysToAgent?" y
    local addkeys="$REPLY_VALUE"

    echo
    echo "   ForwardAgent — пробрасывает ваш ssh-agent на сервер: с сервера можно заходить дальше"
    echo "   по вашим ключам (например, в GitHub). Минус: если сервер взломают, злоумышленник сможет"
    echo "   использовать ваш агент. Безопаснее держать выключенным."
    ask_yn_word "   Включить ForwardAgent?" n
    local fwd="$REPLY_VALUE"

    echo
    echo "   ServerAliveInterval — раз в сколько секунд отправлять серверу «ping»,"
    echo "   чтобы соединение не обрывалось при простое (0 — не отправлять)."
    ask_int "   ServerAliveInterval" 60
    local alive="$REPLY_VALUE" alivemax=0
    if (( alive > 0 )); then
        echo
        echo "   ServerAliveCountMax — сколько «ping» подряд может остаться без ответа,"
        echo "   прежде чем SSH разорвёт соединение."
        ask_int "   ServerAliveCountMax" 1200
        alivemax="$REPLY_VALUE"
        info "Связь будет считаться потерянной через $((alive * alivemax)) сек. (≈ $((alive * alivemax / 3600)) ч.)"
    else
        ask_int "   ServerAliveCountMax" 3
        alivemax="$REPLY_VALUE"
    fi

    # 7. Port
    echo
    echo "7) Порт SSH."
    echo "   Стандартный порт — 22. Его постоянно сканируют боты и перебирают пароли."
    echo "   Для безопасности лучше использовать НЕстандартный порт."
    echo "   Рекомендуемый диапазон: 10000–65535 (порты до 1024 системные, а в диапазоне 1025–9999"
    echo "   много портов, которые занимают популярные программы)."
    echo "     1 — сгенерировать случайный порт (рекомендуется)"
    echo "     2 — указать свой"
    echo "     3 — оставить стандартный 22"
    local port
    read -r -p "   Ваш выбор [1]: " ans
    case "${ans:-1}" in
        2)
            while true; do
                read -r -p "   Введите порт (1024–65535): " port
                if ! [[ "$port" =~ ^[0-9]+$ ]] || (( 10#$port < 1024 || 10#$port > 65535 )); then
                    error "Порт должен быть числом от 1024 до 65535."
                elif port_in_use "$((10#$port))"; then
                    error "Порт $port уже занят другой программой."
                else
                    port=$((10#$port))
                    break
                fi
            done
            ;;
        3) port=22 ;;
        *) port=$(gen_port); info "Сгенерирован порт: $port" ;;
    esac

    # ---- Вывод результата ----
    echo
    echo "${CYAN}============== Скопируйте этот блок в файл config на вашем ПК ==============${NC}"
    cat <<CFG
Host $host
    HostName $ip
    StrictHostKeyChecking $strict
    User $user
    ForwardAgent $fwd
    IdentityFile ~/.ssh/$key
    IdentitiesOnly $idonly
    AddKeysToAgent $addkeys
    ServerAliveInterval $alive
    ServerAliveCountMax $alivemax
    Port $port
CFG
    echo "${CYAN}============================================================================${NC}"

    echo
    echo "Что сделать на вашем ПК (PowerShell):"
    local n=1 line
    if [[ "$key" != "id_ed25519" ]]; then
        echo
        echo " $n) Переименуйте ключи:"
        printf -v line 'Rename-Item "$HOME\\.ssh\\id_ed25519" "%s"' "$key";      cmd "$line"
        printf -v line 'Rename-Item "$HOME\\.ssh\\id_ed25519.pub" "%s.pub"' "$key"; cmd "$line"
        echo "    (на macOS/Linux: mv ~/.ssh/id_ed25519 ~/.ssh/$key && mv ~/.ssh/id_ed25519.pub ~/.ssh/$key.pub)"
        n=$((n + 1))
    fi
    echo
    echo " $n) Создайте файл config:"
    cmd 'New-Item -Path $HOME\.ssh\config -ItemType File'
    echo "    Если файл уже существует, появится ошибка — это нормально, переходите к следующему пункту."
    n=$((n + 1))
    echo
    echo " $n) Откройте файл и вставьте блок выше (в конец файла), затем сохраните:"
    cmd 'Notepad $HOME\.ssh\config'
    n=$((n + 1))
    echo
    echo " $n) Подключайтесь командой:"
    cmd "ssh $host"

    # Применяем порт на сервере
    if [[ "$port" != "22" ]]; then
        echo
        warn "Чтобы подключение по порту $port заработало, SSH на сервере должен слушать этот порт."
        if ask_yes_no "Применить порт $port на сервере сейчас? (порт 22 пока останется открытым)" y; then
            ssh_enable_port "$port"
        else
            warn "Порт на сервере не изменён — подключение по $port не заработает, пока вы его не примените."
        fi
    else
        # Пользователь выбрал стандартный 22 — проверим, слушает ли sshd его
        local cur; cur=$(current_ssh_ports)
        if [[ " $cur " != *" 22 "* ]]; then
            echo
            warn "Сервер сейчас слушает порт(ы): $cur — порт 22 НЕ настроен."
            if ask_yes_no "Добавить порт 22 к существующим?" y; then
                ssh_enable_port 22
            else
                warn "В config записан Port 22, но sshd его не слушает — подключение по 22 не заработает."
            fi
        fi
    fi
}

# ---------- Шаг 4: закрыть старый порт ----------
ssh_step_close_old_port() {
    header "Шаг 4. Закрыть старый порт SSH"
    local -a ports
    local p keep
    read -ra ports <<< "$(current_ssh_ports)"
    if (( ${#ports[@]} < 2 )); then
        info "SSH слушает только один порт (${ports[0]}) — закрывать нечего."
        return 0
    fi
    echo "Сейчас SSH слушает порты: ${ports[*]}"
    keep="${ports[${#ports[@]}-1]}"
    warn "Сначала проверьте вход по новому порту ($keep) в НОВОМ окне: ssh -p $keep пользователь@IP_сервера"
    ask_default "Какой порт оставить?" "$keep"
    keep="$REPLY_VALUE"
    if [[ " ${ports[*]} " != *" $keep "* ]]; then
        error "Порт $keep не входит в список ${ports[*]}."
        return 1
    fi
    if ! ask_yes_no "Вы проверили вход по порту $keep и хотите закрыть остальные порты?" n; then
        echo "Отменено."
        return 0
    fi
    if apply_ssh_ports "$keep"; then
        for p in "${ports[@]}"; do
            [[ "$p" == "$keep" ]] || fw_close_port "$p"
        done
        info "Готово: SSH слушает только порт $keep."
    fi
}

# ---------- Статус SSH ----------
ssh_status() {
    header "Текущее состояние SSH"

    local svc active="не удалось определить"
    for svc in ssh sshd; do
        if systemctl cat "${svc}.service" >/dev/null 2>&1; then
            if systemctl is-active "$svc" >/dev/null 2>&1; then
                active="${GREEN}активна${NC} ($svc)"
            else
                active="${RED}не активна${NC} ($svc)"
            fi
            break
        fi
    done
    echo "Служба SSH: $active"

    echo "Порты по конфигурации (sshd -T): ${YELLOW}$(current_ssh_ports)${NC}"

    if command -v ss >/dev/null 2>&1; then
        local listening
        listening=$(ss -tln 2>/dev/null | awk 'NR>1{print $4}' | grep -Eo '[0-9]+$' | sort -un | tr '\n' ' ')
        echo "Фактически слушают TCP-порты (все процессы): ${listening:-—}"
    fi

    echo "PermitRootLogin: $(sshd_effective permitrootlogin 2>/dev/null || echo '—')"

    if [[ -f "$SSH_SOCKET_DROPIN" ]]; then
        echo "Drop-in ssh.socket: есть ($SSH_SOCKET_DROPIN)"
    else
        echo "Drop-in ssh.socket: нет"
    fi

    echo
    echo "Пользователи с authorized_keys:"
    local u home auth cnt
    for u in $(list_login_users); do
        home=$(getent passwd "$u" | cut -d: -f6)
        auth="$home/.ssh/authorized_keys"
        if [[ -s "$auth" ]] && validate_pubkeys "$auth" 2>/dev/null; then
            cnt=$(grep -cE '^(ssh-(ed25519|rsa)|ecdsa-sha2-|sk-)' "$auth" 2>/dev/null || echo "?")
            echo "  ${GREEN}$u${NC}: $cnt ключ(ей), файл $auth"
        else
            echo "  ${YELLOW}$u${NC}: ключей нет ($auth)"
        fi
    done

    echo
    if command -v ufw >/dev/null 2>&1; then
        echo "ufw: $(ufw status 2>/dev/null | head -1 | sed 's/^Status: //')"
    fi
    if command -v firewall-cmd >/dev/null 2>&1; then
        if firewall-cmd --state >/dev/null 2>&1; then echo "firewalld: активен"; else echo "firewalld: не активен"; fi
    fi
    if command -v getenforce >/dev/null 2>&1; then
        echo "SELinux: $(getenforce)"
    fi
}

# ---------- Меню SSH ----------
show_ssh_menu() {
    local ports
    ports=$(current_ssh_ports 2>/dev/null || echo "?")
    echo
    echo "${CYAN}==============================${NC}"
    echo "${CYAN}   Настройка SSH${NC}"
    echo "${CYAN}==============================${NC}"
    echo "  Текущие порты SSH: ${YELLOW}${ports}${NC}"
    echo "${CYAN}------------------------------${NC}"
    echo "  1) Шаг 1. Как выпустить ключи на вашем ПК (инструкция)"
    echo "  2) Шаг 2. Добавить публичный ключ на сервер"
    echo "  3) Шаг 3. Собрать блок для файла config и настроить порт"
    echo "  4) Шаг 4. Закрыть старый порт 22 (после проверки входа)"
    echo "  5) Показать текущее состояние SSH"
    echo "  0) Назад"
    echo "${CYAN}------------------------------${NC}"
}

ssh_menu() {
    local choice
    while true; do
        show_ssh_menu
        read -r -p "Выберите пункт: " choice
        case "$choice" in
            1) ssh_step_local_keys ;;
            2) ssh_step_server_key ;;
            3) ssh_step_config ;;
            4) ssh_step_close_old_port ;;
            5) ssh_status ;;
            0) return 0 ;;
            *) error "Неверный выбор, введите 0–5." ;;
        esac
    done
}

# =====================================================================
#                         ГЛАВНОЕ МЕНЮ
# =====================================================================

show_menu() {
    echo
    echo "${CYAN}==============================${NC}"
    echo "${CYAN}   Настройка сервера${NC}"
    echo "${CYAN}==============================${NC}"
    echo "  1) Сменить пароль root"
    echo "  2) Создать пользователя с правами sudo"
    echo "  3) Настройка SSH"
    echo "  0) Выход"
    echo "${CYAN}------------------------------${NC}"
}

main() {
    if [[ $EUID -ne 0 ]]; then
        error "Скрипт нужно запускать от root (или через sudo)."
        exit 1
    fi
    local choice
    while true; do
        show_menu
        read -r -p "Выберите пункт: " choice
        case "$choice" in
            1) change_root_password ;;
            2) create_sudo_user ;;
            3) ssh_menu ;;
            0) echo "Выход."; exit 0 ;;
            *) error "Неверный выбор, введите 0, 1, 2 или 3." ;;
        esac
    done
}

# Запускаем меню только при прямом запуске (чтобы файл можно было подключать для тестов)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi