#!/usr/bin/env bash
# install.sh - установка zapret-linux в /opt/zapret-linux (нужен root)
set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="${ZAPRET_INSTALL_DIR:-/opt/zapret-linux}"
UNIT_NAME="zapret-linux.service"
UNIT_PATH="/etc/systemd/system/$UNIT_NAME"
BIN_LINK="/usr/local/bin/zapretctl"
SYSCTL_FILE="/etc/sysctl.d/90-zapret-linux.conf"
MODULES_FILE="/etc/modules-load.d/zapret-linux.conf"

if [ "$(id -u)" -ne 0 ]; then
	echo "[ERROR] Запустите установку через sudo: sudo ./install.sh" >&2
	exit 1
fi

if [ ! -f "$SRC/zapretctl" ] || [ ! -d "$SRC/strategies" ] || [ ! -x "$SRC/bin/nfqws2" ]; then
	echo "[ERROR] Каталог $SRC не похож на проект zapret-linux (нет zapretctl/strategies/bin/nfqws2)." >&2
	exit 1
fi

if [ ! -d /run/systemd/system ]; then
	echo "[WARN] systemd не активен (контейнер/чрут?) — юнит будет установлен, но запускать придётся вручную." >&2
fi

# --- Проверка зависимостей ---------------------------------------------------
missing=""
for c in nft curl ip sha256sum awk sed grep pgrep timeout; do
	command -v "$c" >/dev/null 2>&1 || missing="$missing $c"
done
if [ -n "$missing" ]; then
	echo "[ERROR] Не найдены обязательные утилиты:$missing" >&2
	echo "        Установите пакеты: nftables curl iproute2 coreutils gawk grep procps-ng" >&2
	exit 1
fi
if command -v ping >/dev/null 2>&1; then :; else
	echo "[WARN] ping не найден — установите пакет iputils для проверок задержки в тестах." >&2
fi
if command -v jq >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1; then :; else
	echo "[WARN] jq/python3 не найдены — DPI-тесты (TCP 16-20) работать не смогут." >&2
fi
if ! command -v systemctl >/dev/null 2>&1; then
	echo "[WARN] systemctl не найден — служба systemd установлена не будет." >&2
fi
if [ "$INSTALL_DIR" != "/opt/zapret-linux" ]; then
	echo "[INFO] Нестандартный каталог установки: $INSTALL_DIR"
fi
if printf '%s' "$INSTALL_DIR" | grep -q '[[:space:]]'; then
	echo "[WARN] Путь установки содержит пробелы: $INSTALL_DIR" >&2
fi

echo "[1/6] Остановка работающего zapret-linux (если был запущен)..."
if [ -f "$UNIT_PATH" ] && command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
	systemctl stop "$UNIT_NAME" >/dev/null 2>&1 || true
fi
# Останавливаем standalone-процессы старой установки
if [ -x "$INSTALL_DIR/zapretctl" ]; then
	"$INSTALL_DIR/zapretctl" stop >/dev/null 2>&1 || true
fi
# На случай частичной установки — чистим таблицу
nft delete table inet zapret_linux 2>/dev/null || true

echo "[2/6] Копирование файлов в $INSTALL_DIR..."
mkdir -p "$INSTALL_DIR" || exit 1
mkdir -p "$INSTALL_DIR"/{bin,lua,lists,strategies,utils,lib,config,systemd}

# --- Программные файлы (обновляются всегда) ---------------------------------
install -m 755 "$SRC/bin/nfqws2" "$INSTALL_DIR/bin/nfqws2" || exit 1
for f in "$SRC"/bin/*.bin; do
	[ -e "$f" ] || continue
	case "$(basename "$f")" in
		ACTIVE_DISCORD_UDP.bin|ACTIVE_GAME_UDP.bin)
			# Активные фейки не перезаписываем, если уже существуют (пользователь мог их заменить)
			[ -f "$INSTALL_DIR/bin/$(basename "$f")" ] || install -m 644 "$f" "$INSTALL_DIR/bin/"
			;;
		*)
			install -m 644 "$f" "$INSTALL_DIR/bin/"
			;;
	esac
done
for f in "$SRC"/lua/*.lua; do
	[ -e "$f" ] || continue
	install -m 644 "$f" "$INSTALL_DIR/lua/"
done
rm -f "$INSTALL_DIR"/strategies/*.args 2>/dev/null || true
for f in "$SRC"/strategies/*.args; do
	[ -e "$f" ] || continue
	install -m 644 "$f" "$INSTALL_DIR/strategies/"
done
install -m 644 "$SRC/lib/common.sh" "$INSTALL_DIR/lib/common.sh" || exit 1
install -m 755 "$SRC/zapretctl" "$INSTALL_DIR/zapretctl" || exit 1
install -m 755 "$SRC/utils/test-zapret.sh" "$INSTALL_DIR/utils/test-zapret.sh" 2>/dev/null || true
install -m 644 "$SRC/utils/targets.txt" "$INSTALL_DIR/utils/targets.txt"
install -m 644 "$SRC/utils/hosts.flowseal" "$INSTALL_DIR/utils/hosts.flowseal" 2>/dev/null || true
install -m 644 "$SRC/LICENSE.txt" "$INSTALL_DIR/LICENSE.txt" 2>/dev/null || true
install -m 644 "$SRC/README.md" "$INSTALL_DIR/README.md" 2>/dev/null || true
install -m 644 "$SRC/systemd/zapret-linux.service" "$INSTALL_DIR/systemd/zapret-linux.service"
install -m 755 "$SRC/uninstall.sh" "$INSTALL_DIR/uninstall.sh" 2>/dev/null || true

# --- Списки (не перезаписываем существующие, чтобы сохранить состояние) -----
for f in ipset-exclude-user.txt list-general-user.txt list-exclude-user.txt ipset-exclude.txt list-exclude.txt list-general.txt list-google.txt; do
	if [ -f "$SRC/lists/$f" ] && [ ! -f "$INSTALL_DIR/lists/$f" ]; then
		install -m 644 "$SRC/lists/$f" "$INSTALL_DIR/lists/$f"
	fi
done
if [ ! -f "$INSTALL_DIR/lists/ipset-all.txt" ] && [ -f "$SRC/lists/ipset-all.txt" ]; then
	install -m 644 "$SRC/lists/ipset-all.txt" "$INSTALL_DIR/lists/ipset-all.txt"
fi
if [ ! -f "$INSTALL_DIR/lists/ipset-all.txt.backup" ] && [ -f "$SRC/lists/ipset-all.txt.backup" ]; then
	install -m 644 "$SRC/lists/ipset-all.txt.backup" "$INSTALL_DIR/lists/ipset-all.txt.backup"
fi

# --- Флаги настроек (game filter / youtube ws / update check) ---------------
for f in game_filter.enabled youtube_ws.enabled check_updates.enabled; do
	if [ -f "$SRC/utils/$f" ] && [ ! -f "$INSTALL_DIR/utils/$f" ]; then
		install -m 644 "$SRC/utils/$f" "$INSTALL_DIR/utils/$f"
	fi
done
# Если в исходнике update check отсутствует, а в установке тоже нет — оставляем как есть.

echo "[3/6] Создание симлинка $BIN_LINK..."
mkdir -p "$(dirname "$BIN_LINK")"
ln -sfn "$INSTALL_DIR/zapretctl" "$BIN_LINK"

echo "[4/6] Установка параметров ядра..."
mkdir -p /etc/sysctl.d /etc/modules-load.d
cat > "$SYSCTL_FILE" <<'EOF'
# zapret-linux: требуется для корректной работы nfqws2 с conntrack
net.netfilter.nf_conntrack_tcp_be_liberal = 1
EOF
cat > "$MODULES_FILE" <<'EOF'
nfnetlink_queue
nf_conntrack
EOF
modprobe nfnetlink_queue 2>/dev/null || true
modprobe nf_conntrack 2>/dev/null || true
sysctl -q -w net.netfilter.nf_conntrack_tcp_be_liberal=1 2>/dev/null || true

echo "[5/6] Установка systemd-юнита $UNIT_NAME..."
if command -v systemctl >/dev/null 2>&1; then
	sed "s|@ROOT@|$INSTALL_DIR|g" "$SRC/systemd/zapret-linux.service" > "$UNIT_PATH" || exit 1
	chmod 644 "$UNIT_PATH"
	if [ -d /run/systemd/system ]; then
		systemctl daemon-reload || true
		systemctl enable "$UNIT_NAME" >/dev/null 2>&1 || true
	fi
else
	echo "[WARN] systemctl отсутствует — юнит не установлен."
fi

echo "[6/6] Готово."
echo
echo "Установлено в: $INSTALL_DIR"
echo "Команда:       zapretctl (симлинк $BIN_LINK)"
echo
echo "Дальше:"
echo "  sudo zapretctl menu               — интерактивное меню"
echo "  sudo zapretctl install-service general   — установить и запустить службу"
echo "  zapretctl list                    — список стратегий"
echo "  sudo zapretctl status             — состояние"
echo
echo "Пример: sudo zapretctl install-service 'general (ALT13)'"
