#!/usr/bin/env bash
#
# server_setup.sh — простое меню для первоначальной настройки сервера
#   1) Сменить пароль root
#   2) Создать пользователя с правами sudo
#   0) Выход
#
# Запуск: sudo bash server_setup.sh

set -u

# ---------- Цвета ----------
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

info()  { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
error() { echo -e "${RED}[ОШИБКА]${NC} $*" >&2; }

# ---------- Проверка прав ----------
if [[ $EUID -ne 0 ]]; then
    error "Скрипт нужно запускать от root (или через sudo)."
    exit 1
fi

# ---------- Определяем группу с правами sudo ----------
# Debian/Ubuntu -> sudo, RHEL/CentOS/Rocky/Alma/Fedora -> wheel
detect_sudo_group() {
    if getent group sudo >/dev/null 2>&1; then
        echo "sudo"
    elif getent group wheel >/dev/null 2>&1; then
        echo "wheel"
    else
        echo ""
    fi
}

# ---------- Запрос пароля с подтверждением ----------
# Результат кладёт в глобальную переменную PASSWORD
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
            read -r -p "Всё равно использовать? [y/N]: " ans
            [[ "$ans" =~ ^[Yy]$ ]] || continue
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

# ---------- 1. Смена пароля root ----------
change_root_password() {
    echo -e "\n${CYAN}=== Смена пароля пользователя root ===${NC}"
    ask_password
    if echo "root:${PASSWORD}" | chpasswd; then
        info "Пароль root успешно изменён."
    else
        error "Не удалось изменить пароль root."
    fi
    PASSWORD=""
}

# ---------- 2. Создание пользователя с sudo ----------
create_sudo_user() {
    echo -e "\n${CYAN}=== Создание пользователя с правами sudo ===${NC}"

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
        read -r -p "Добавить его в группу $sudo_group? [y/N]: " ans
        if [[ "$ans" =~ ^[Yy]$ ]]; then
            usermod -aG "$sudo_group" "$username" \
                && info "Пользователь '$username' добавлен в группу $sudo_group." \
                || error "Не удалось добавить в группу."
        fi
        return 0
    fi

    ask_password

    if useradd -m -s /bin/bash "$username"; then
        echo "${username}:${PASSWORD}" | chpasswd
        usermod -aG "$sudo_group" "$username"
        info "Пользователь '$username' создан и добавлен в группу $sudo_group."
        echo "    Проверка: su - $username  →  sudo whoami  (должно вывести root)"
    else
        error "Не удалось создать пользователя '$username'."
    fi
    PASSWORD=""
}

# ---------- Меню ----------
show_menu() {
    echo -e "\n${CYAN}==============================${NC}"
    echo -e "${CYAN}   Настройка сервера${NC}"
    echo -e "${CYAN}==============================${NC}"
    echo "  1) Сменить пароль root"
    echo "  2) Создать пользователя с правами sudo"
    echo "  0) Выход"
    echo -e "${CYAN}------------------------------${NC}"
}

while true; do
    show_menu
    read -r -p "Выберите пункт: " choice
    case "$choice" in
        1) change_root_password ;;
        2) create_sudo_user ;;
        0) echo "Выход."; exit 0 ;;
        *) error "Неверный выбор, введите 0, 1 или 2." ;;
    esac
done
