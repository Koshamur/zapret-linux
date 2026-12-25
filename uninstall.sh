#!/usr/bin/env bash
# uninstall.sh - удаление zapret-linux (нужен root)
set -uo pipefail

INSTALL_DIR="${ZAPRET_INSTALL_DIR:-/opt/zapret-linux}"
UNIT_NAME="zapret-linux.service"
UNIT_PATH="/etc/systemd/system/$UNIT_NAME"
BIN_LINK="/usr/local/bin/zapretctl"
SYSCTL_FILE="/etc/sysctl.d/90-zapret-linux.conf"
MODULES_FILE="/etc/modules-load.d/zapret-linux.conf"
HOSTS_BEGIN="# >>> zapret-linux hosts begin >>>"
HOSTS_END="# <<< zapret-linux hosts end <<<"

if [ "$(id -u)" -ne 0 ]; then
	echo "[ERROR] Запустите удаление через sudo: sudo ./uninstall.sh" >&2
	exit 1
fi

if [ "${1:-}" != "-y" ] && [ "${1:-}" != "--yes" ]; then
	printf 'Удалить zapret-linux из %s, systemd-службу и правила nftables? [y/N] ' "$INSTALL_DIR"
	read -r answer || answer=""
	case "${answer,,}" in
		y|yes|д|да) ;;
		*) echo "Отменено."; exit 0 ;;
	esac
fi

echo "[1/5] Остановка и удаление службы..."
if [ -f "$UNIT_PATH" ] && command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
	systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
fi
if [ -x "$INSTALL_DIR/zapretctl" ]; then
	"$INSTALL_DIR/zapretctl" stop >/dev/null 2>&1 || true
fi
rm -f "$UNIT_PATH"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
	systemctl daemon-reload >/dev/null 2>&1 || true
fi

echo "[2/5] Удаление правил nftables..."
nft delete table inet zapret_linux 2>/dev/null || true

echo "[3/5] Удаление системных файлов..."
rm -f "$BIN_LINK"
rm -f "$SYSCTL_FILE"
rm -f "$MODULES_FILE"
rm -rf /run/zapret-linux
sysctl -q -w net.netfilter.nf_conntrack_tcp_be_liberal=0 2>/dev/null || true

echo "[4/5] Удаление $INSTALL_DIR..."
case "$INSTALL_DIR" in
	/|/opt|/usr|/etc|/home) echo "[ERROR] Подозрительный путь удаления: $INSTALL_DIR" >&2; exit 1 ;;
esac
rm -rf "$INSTALL_DIR"

echo "[5/5] Готово."
echo
if [ -f /etc/hosts ] && grep -qF "$HOSTS_BEGIN" /etc/hosts; then
	echo "Примечание: управляемый блок zapret-linux в /etc/hosts оставлен."
	echo "Чтобы удалить его: sudo sed -i '/^# >>> zapret-linux hosts begin >>>$/,/^# <<< zapret-linux hosts end <<<$/d' /etc/hosts"
fi
echo "Бэкап /etc/hosts (если создавался): /etc/hosts.zapret-linux.bak"
