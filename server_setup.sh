#!/bin/bash

########################################
# SERVER SETUP by RAF-LEGIZ
########################################

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

pause() {
    echo ""
    read -p "Нажмите Enter для продолжения..."
}

get_server_ip() {
    SERVER_IP=$(hostname -I 2>/dev/null | awk '{print $1}')

    if [ -z "$SERVER_IP" ]; then
        SERVER_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '{print $7;exit}')
    fi
}

#################################################
# Подключение с ПК
#################################################

ssh_client_guide() {

    clear
    echo -e "${BLUE}========================================${NC}"
    echo -e "${BLUE}  НАСТРОЙКА SSH ПОДКЛЮЧЕНИЯ НА ПК${NC}"
    echo -e "${BLUE}========================================${NC}"
    echo ""

    read -p "Как назвать подключение? : " SSH_HOST

    read -p "Введите имя пользователя сервера (root/user): " SSH_USER

    read -p "Как назвать SSH ключ? : " SSH_KEY_NAME

    echo ""
    echo "Выберите режим проверки ключей:"
    echo "1) no"
    echo "2) ask (рекомендуется)"
    echo ""

    read -p "Ваш выбор: " CHECKING

    if [ "$CHECKING" = "1" ]; then
        STRICT_MODE="no"
    else
        STRICT_MODE="ask"
    fi

    echo ""

    read -p "ServerAliveInterval (рекомендуется 60): " ALIVE_INTERVAL

    [ -z "$ALIVE_INTERVAL" ] && ALIVE_INTERVAL="60"

    echo ""

    read -p "ServerAliveCountMax (рекомендуется 10): " ALIVE_COUNT

    [ -z "$ALIVE_COUNT" ] && ALIVE_COUNT="10"

    echo ""
    echo "SSH Порт:"
    echo "1) 22"
    echo "2) Указать свой"
    echo "3) Сгенерировать безопасный"
    echo ""

    read -p "Выберите вариант: " PORT_MODE

    case $PORT_MODE in
        1)
            SSH_PORT="22"
            ;;
        2)
            read -p "Введите порт: " SSH_PORT
            ;;
        3)
            SSH_PORT=$(shuf -i 20000-65000 -n 1)
            echo ""
            echo -e "${GREEN}Сгенерирован порт: ${SSH_PORT}${NC}"
            ;;
        *)
            SSH_PORT="22"
            ;;
    esac

    get_server_ip

    clear

    echo "========================================"
    echo "ШАГ 1. СОЗДАНИЕ SSH КЛЮЧЕЙ"
    echo "========================================"
    echo ""

    echo "Windows/Linux/macOS:"
    echo ""

    echo 'ssh-keygen -t ed25519 -C "Administrative Server"'

    echo ""
    echo "Просмотр публичного ключа:"
    echo ""

    echo "Linux/macOS:"
    echo "cat ~/.ssh/id_ed25519.pub"

    echo ""
    echo "Windows PowerShell:"
    echo 'type $HOME\.ssh\id_ed25519.pub'

    echo ""
    echo "========================================"
    echo "ПЕРЕИМЕНОВАНИЕ КЛЮЧА"
    echo "========================================"
    echo ""

    echo "Linux/macOS:"
    echo "mv ~/.ssh/id_ed25519 ~/.ssh/$SSH_KEY_NAME"
    echo "mv ~/.ssh/id_ed25519.pub ~/.ssh/$SSH_KEY_NAME.pub"

    echo ""
    echo "Windows PowerShell:"
    echo "Rename-Item \$HOME\.ssh\id_ed25519 \$HOME\.ssh\$SSH_KEY_NAME"
    echo "Rename-Item \$HOME\.ssh\id_ed25519.pub \$HOME\.ssh\$SSH_KEY_NAME.pub"

    echo ""
    echo "========================================"
    echo "ГОТОВЫЙ CONFIG"
    echo "========================================"
    echo ""

cat << EOF

Host $SSH_HOST
    HostName $SERVER_IP
    StrictHostKeyChecking $STRICT_MODE
    User $SSH_USER
    ForwardAgent yes
    IdentityFile ~/.ssh/$SSH_KEY_NAME
    IdentitiesOnly yes
    AddKeysToAgent yes
    ServerAliveInterval $ALIVE_INTERVAL
    ServerAliveCountMax $ALIVE_COUNT
    Port $SSH_PORT

EOF

    echo ""
    echo "Создать файл config:"
    echo ""

    echo "Windows PowerShell:"
    echo 'New-Item -Path $HOME\.ssh\config -ItemType File'
    echo 'notepad $HOME\.ssh\config'

    echo ""
    echo "Linux:"
    echo "touch ~/.ssh/config"
    echo "nano ~/.ssh/config"

    pause
}

#################################################
# Подготовка сервера
#################################################

ssh_server_setup() {

    clear

    echo "========================================"
    echo "ПОДГОТОВКА СЕРВЕРА"
    echo "========================================"
    echo ""

    read -p "Создали публичный и приватный SSH ключ? (yes/no): " KEYS_CREATED

    if [[ "$KEYS_CREATED" != "yes" ]]; then

        echo ""
        echo -e "${RED}Сначала создайте SSH ключ на ПК.${NC}"
        pause
        return

    fi

    echo ""
    echo "Проверяю Nano..."

    if ! command -v nano >/dev/null 2>&1; then

        echo "Nano отсутствует. Устанавливаю..."

        apt update
        apt install nano -y

    fi

    echo ""
    echo "Создаем каталог .ssh"

    mkdir -p ~/.ssh

    chmod 700 ~/.ssh

    echo ""
    echo "Создаем authorized_keys"

    touch ~/.ssh/authorized_keys

    chmod 600 ~/.ssh/authorized_keys

    echo ""
    echo "Открываю файл для вставки публичного ключа"

    sleep 2

    nano ~/.ssh/authorized_keys

    echo ""
    read -p "Публичный ключ вставлен? (yes/no): " KEY_INSERTED

    if [[ "$KEY_INSERTED" != "yes" ]]; then

        echo ""
        echo "Настройка остановлена."

        pause
        return
    fi

    echo ""

    CURRENT_USER=$(whoami)

    if [ "$CURRENT_USER" = "root" ]; then

        echo ""
        echo "Вы вошли под root."

        read -p "Включить вход root только по SSH ключу? (yes/no): " ROOT_PROTECT

        if [[ "$ROOT_PROTECT" == "yes" ]]; then

            cp /etc/ssh/sshd_config /etc/ssh/sshd_config.backup

            sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config

            if sshd -t; then

                systemctl restart ssh 2>/dev/null || true
                systemctl restart sshd 2>/dev/null || true

                echo ""
                echo -e "${GREEN}Root переведен на авторизацию по SSH ключу.${NC}"

            else

                echo ""
                echo -e "${RED}Ошибка конфигурации SSH.${NC}"

                cp /etc/ssh/sshd_config.backup /etc/ssh/sshd_config

            fi
        fi
    fi

    echo ""

    echo -e "${GREEN}Настройка завершена.${NC}"

    pause
}

#################################################
# SSH Меню
#################################################

ssh_menu() {

    while true
    do

        clear

        echo "========================================"
        echo "              SSH MENU"
        echo "========================================"
        echo ""
        echo "1) Подготовка подключения на ПК"
        echo "2) Настройка сервера под SSH ключи"
        echo "0) Назад"
        echo ""

        read -p "Выберите действие: " ACTION

        case $ACTION in

            1)
                ssh_client_guide
                ;;

            2)
                ssh_server_setup
                ;;

            0)
                break
                ;;

            *)
                echo "Неверный выбор"
                sleep 2
                ;;

        esac

    done
}

#################################################
# Главное меню
#################################################

main_menu() {

    while true
    do

        clear

        echo "========================================"
        echo "      SERVER SETUP by RAF-LEGIZ"
        echo "========================================"
        echo ""
        echo "1) SSH Настройка"
        echo "0) Выход"
        echo ""

        read -p "Выберите действие: " ACTION

        case $ACTION in

            1)
                ssh_menu
                ;;

            0)
                exit 0
                ;;

            *)
                echo "Неверный выбор"
                sleep 2
                ;;

        esac

    done
}

main_menu
