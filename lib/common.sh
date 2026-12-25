# shellcheck shell=bash
# Common library for zapret-linux (sourced by zapretctl and utils/test-zapret.sh)
# Requires ZAPRET_ROOT to be set before sourcing.

: "${ZAPRET_ROOT:?ZAPRET_ROOT must be set before sourcing common.sh}"

ROOT="$ZAPRET_ROOT"
BIN="$ROOT/bin"
LUA="$ROOT/lua"
LISTS="$ROOT/lists"
UTILS="$ROOT/utils"
STRATEGIES="$ROOT/strategies"
CONFIG_DIR="$ROOT/config"
NFQWS2="$BIN/nfqws2"

VERSION="2.0.0-linux"
SERVICE_NAME="zapret-linux.service"
UNIT_PATH="/etc/systemd/system/$SERVICE_NAME"
RUNTIME_DIR="${ZAPRET_RUNTIME_DIR:-/run/zapret-linux}"
PIDFILE="$RUNTIME_DIR/nfqws2.pid"
NFT_TABLE="zapret_linux"
QNUM=300
FW_MARK=0x40000000
DESYNC_MARK=0x40000000
DESYNC_MARK_POSTNAT=0x20000000

TCP_BASE_PORTS="80,443,2053,2083,2087,2096,8443"
UDP_BASE_PORTS="443,19294-19344,50000-50100"
PKT_TCP_OUT=20
PKT_TCP_IN=10
PKT_UDP_OUT=5
PKT_UDP_IN=3

# Upstream Flowseal list endpoints (same as in the Windows bundle)
IPSET_URL="https://raw.githubusercontent.com/Flowseal/zapret-discord-youtube/refs/heads/main/.service/ipset-service.txt"
HOSTS_URL="https://raw.githubusercontent.com/Flowseal/zapret-discord-youtube/refs/heads/main/.service/hosts"

HOSTS_FILE="${ZAPRET_HOSTS_FILE:-/etc/hosts}"
HOSTS_BACKUP="${ZAPRET_HOSTS_BACKUP:-/etc/hosts.zapret-linux.bak}"
HOSTS_BEGIN="# >>> zapret-linux hosts begin >>>"
HOSTS_END="# <<< zapret-linux hosts end <<<"

if [ -t 1 ]; then
	C_RED=$'\e[31m'
	C_GREEN=$'\e[32m'
	C_YELLOW=$'\e[33m'
	C_CYAN=$'\e[36m'
	C_DIM=$'\e[2m'
	C_BOLD=$'\e[1m'
	C_NC=$'\e[0m'
else
	C_RED="" C_GREEN="" C_YELLOW="" C_CYAN="" C_DIM="" C_BOLD="" C_NC=""
fi

print_green()  { printf '%s%s%s\n' "$C_GREEN"  "$*" "$C_NC"; }
print_red()    { printf '%s%s%s\n' "$C_RED"    "$*" "$C_NC"; }
print_yellow() { printf '%s%s%s\n' "$C_YELLOW" "$*" "$C_NC"; }
print_cyan()   { printf '%s%s%s\n' "$C_CYAN"   "$*" "$C_NC"; }
print_dim()    { printf '%s%s%s\n' "$C_DIM"    "$*" "$C_NC"; }

die() {
	print_red "[ERROR] $*"
	exit 1
}

have() { command -v "$1" >/dev/null 2>&1; }

require_root() {
	if [ "$(id -u)" -ne 0 ]; then
		die "Эта команда требует права root (запустите через sudo)."
	fi
}

pause() {
	if [ -t 0 ]; then
		read -r -p "Нажмите Enter для продолжения..." _ || true
	fi
}

# Sorted strategy names (without .args), natural order like service.bat sorting
list_strategies() {
	find "$STRATEGIES" -maxdepth 1 -type f -name '*.args' -printf '%f\n' 2>/dev/null \
		| sed 's/\.args$//' | sort -V
}

# Map a user supplied strategy name/index to the canonical strategy name
resolve_strategy() {
	local input="${1:-}"
	[ -n "$input" ] || return 1
	local -a names=()
	mapfile -t names < <(list_strategies)
	if [[ "$input" =~ ^[0-9]+$ ]]; then
		local idx=$((10#$input))
		if [ "$idx" -ge 1 ] && [ "$idx" -le "${#names[@]}" ]; then
			printf '%s\n' "${names[$((idx - 1))]}"
			return 0
		fi
		return 1
	fi
	input="${input%.args}"
	input="${input%.bat}"
	local n
	for n in "${names[@]}"; do
		if [ "$n" = "$input" ]; then
			printf '%s\n' "$n"
			return 0
		fi
	done
	return 1
}

get_active_strategy() {
	local f="$CONFIG_DIR/active_strategy"
	[ -f "$f" ] || return 1
	local name=""
	IFS= read -r name < "$f" || true
	name="${name%$'\r'}"
	[ -n "$name" ] || return 1
	printf '%s\n' "$name"
}

# Analog of service.bat :load_user_lists
load_user_lists() {
	[ -d "$LISTS" ] || mkdir -p "$LISTS" 2>/dev/null || return 0
	[ -w "$LISTS" ] || return 0
	if [ ! -f "$LISTS/ipset-exclude-user.txt" ]; then
		printf '203.0.113.113/32\n' > "$LISTS/ipset-exclude-user.txt"
	fi
	if [ ! -f "$LISTS/list-general-user.txt" ]; then
		printf '# Never leave this file empty\ndomain.example.abc\n' > "$LISTS/list-general-user.txt"
	fi
	if [ ! -f "$LISTS/list-exclude-user.txt" ]; then
		printf 'domain.example.abc\n' > "$LISTS/list-exclude-user.txt"
	fi
}

# ----------------------------- Game Filter ---------------------------------

# Prints normalized port range string or returns 1
validate_range() {
	local input="${1:-}"
	input="$(printf '%s' "$input" | tr -d '[:space:]')"
	[ -n "$input" ] || return 1
	[[ "$input" =~ ^[1-9][0-9]*(-[1-9][0-9]*)?(,[1-9][0-9]*(-[1-9][0-9]*)?)*$ ]] || return 1
	local -a items=()
	IFS=',' read -r -a items <<< "$input"
	local item start end
	for item in "${items[@]}"; do
		if [[ "$item" == *-* ]]; then
			start="${item%-*}"
			end="${item#*-}"
		else
			start="$item"
			end="$item"
		fi
		[ "${#start}" -le 5 ] && [ "${#end}" -le 5 ] || return 1
		(( 10#$start >= 1 && 10#$end <= 65535 && 10#$start <= 10#$end )) || return 1
	done
	printf '%s' "$input"
}

# Loads GF_MODE, GF_STATUS, GF_TCP_RANGE, GF_UDP_RANGE, GF_TCP, GF_UDP
game_load() {
	GF_MODE=disabled
	GF_TCP_RANGE="1024-65535"
	GF_UDP_RANGE="1024-65535"
	GF_STATUS="disabled"
	GF_TCP=12
	GF_UDP=12

	local file="$UTILS/game_filter.enabled"
	local tcp_cand="" udp_cand="" key val
	if [ -f "$file" ]; then
		while IFS='=' read -r key val || [ -n "$key" ]; do
			key="${key%$'\r'}"; val="${val%$'\r'}"
			key="${key,,}"
			case "$key" in
				mode) GF_MODE="${val,,}" ;;
				all)  GF_MODE="all" ;;
				udp)
					if [ -z "$val" ]; then GF_MODE="udp"; else udp_cand="$val"; fi
					;;
				tcp)
					if [ -z "$val" ]; then GF_MODE="tcp"; else tcp_cand="$val"; fi
					;;
			esac
		done < "$file"
	fi

	local v
	if v="$(validate_range "$tcp_cand")"; then GF_TCP_RANGE="$v"; fi
	if v="$(validate_range "$udp_cand")"; then GF_UDP_RANGE="$v"; fi

	case "${GF_MODE,,}" in
		all) GF_MODE="all"; GF_STATUS="enabled (TCP and UDP)"; GF_TCP="$GF_TCP_RANGE"; GF_UDP="$GF_UDP_RANGE" ;;
		tcp) GF_MODE="tcp"; GF_STATUS="enabled (TCP)"; GF_TCP="$GF_TCP_RANGE"; GF_UDP=12 ;;
		udp) GF_MODE="udp"; GF_STATUS="enabled (UDP)"; GF_TCP=12; GF_UDP="$GF_UDP_RANGE" ;;
		*)   GF_MODE="disabled"; GF_STATUS="disabled"; GF_TCP=12; GF_UDP=12 ;;
	esac
}

game_save() {
	mkdir -p "$UTILS"
	{
		printf 'mode=%s\n' "$GF_MODE"
		printf 'tcp=%s\n' "$GF_TCP_RANGE"
		printf 'udp=%s\n' "$GF_UDP_RANGE"
	} > "$UTILS/game_filter.enabled"
}

# ----------------------------- YouTube WS -----------------------------------

# Loads YWS_MODE, YWS_OPTIONS (array), YWS_PROFILE (array)
yws_build() {
	YWS_MODE="ws-disorder"
	local file="$UTILS/youtube_ws.enabled"
	if [ -f "$file" ]; then
		local key val
		YWS_MODE=""
		while IFS='=' read -r key val || [ -n "$key" ]; do
			key="${key%$'\r'}"; val="${val%$'\r'}"
			if [ "${key,,}" = "mode" ]; then
				YWS_MODE="${val,,}"
			fi
		done < "$file"
		case "$YWS_MODE" in
			disabled|ws-fake|ws-disorder|ws-disorder2) ;;
			*) YWS_MODE="disabled" ;;
		esac
	fi

	YWS_OPTIONS=()
	YWS_PROFILE=()
	local -a actions=()
	case "$YWS_MODE" in
		ws-fake)
			YWS_OPTIONS=(--ipcache-hostname=1 --lua-init=@lua/wssize-retry.lua --blob=gz:0x00000000)
			actions=(--lua-desync=fake:blob=gz:tcp_seq=-10000:tcp_ack=-66000:ip_id=zero:repeats=5 \
				--lua-desync=multidisorder:pos=1,midsld:ip_id=zero)
			;;
		ws-disorder)
			YWS_OPTIONS=(--ipcache-hostname=1 --lua-init=@lua/wssize-retry.lua)
			actions=(--lua-desync=multidisorder:pos=1,midsld-1:ip_id=zero)
			;;
		ws-disorder2)
			YWS_OPTIONS=(--ipcache-hostname=1 --lua-init=@lua/wssize-retry.lua)
			actions=(--lua-desync=multidisorder:pos=1,sld+2,midsld+2,endhost-3:ip_id=zero)
			;;
		disabled)
			return 0
			;;
	esac

	# Both launch paths resolve wssize-retry.lua from lua/ (cwd = project root)
	YWS_PROFILE=(
		--name=GooglevideoWS
		--filter-tcp=443
		--hostlist-domains=googlevideo.com
		--payload=all
		--lua-desync=wssize_first_retry
		--lua-desync=wssize_fixer:wsize=1:scale=1
		--payload=tls_client_hello
		"${actions[@]}"
		--new
	)
}

yws_save() {
	mkdir -p "$UTILS"
	printf 'mode=%s\n' "$YWS_MODE" > "$UTILS/youtube_ws.enabled"
}

# ----------------------------- Strategy args --------------------------------

# build_nfqws_args <strategy> <array_name>
# Expands %GameFilterTCP%, %GameFilterUDP%, %YoutubeWSOptions%, %YoutubeWSProfile%
build_nfqws_args() {
	local strategy="$1"
	local -n _out="$2"
	_out=()
	local file="$STRATEGIES/$strategy.args"
	[ -f "$file" ] || return 1

	game_load
	yws_build

	local line
	while IFS= read -r line || [ -n "$line" ]; do
		line="${line%$'\r'}"
		[ -z "$line" ] && continue
		case "$line" in
			'#'*) continue ;;
		esac
		if [ "$line" = "%YoutubeWSOptions%" ]; then
			if [ "${#YWS_OPTIONS[@]}" -gt 0 ]; then
				_out+=("${YWS_OPTIONS[@]}")
			fi
			continue
		fi
		if [ "$line" = "%YoutubeWSProfile%" ]; then
			if [ "${#YWS_PROFILE[@]}" -gt 0 ]; then
				_out+=("${YWS_PROFILE[@]}")
			fi
			continue
		fi
		line="${line//%GameFilterTCP%/$GF_TCP}"
		line="${line//%GameFilterUDP%/$GF_UDP}"
		_out+=("$line")
	done < "$file"
	return 0
}

# ----------------------------- nftables -------------------------------------

fw_apply() {
	local tcp_extra_post="" udp_extra_post="" tcp_extra_pre="" udp_extra_pre=""
	game_load
	if [ "$GF_TCP" != "12" ]; then
		tcp_extra_post="    meta mark & $DESYNC_MARK == 0 tcp dport { $GF_TCP } ct original packets 1-$PKT_TCP_OUT ct mark set ct mark | $DESYNC_MARK meta mark set meta mark | $DESYNC_MARK_POSTNAT queue num $QNUM bypass"$'\n'
		tcp_extra_pre="    meta mark & $DESYNC_MARK == 0 tcp sport { $GF_TCP } ct reply packets 1-$PKT_TCP_IN ct mark set ct mark | $DESYNC_MARK queue num $QNUM bypass"$'\n'
	fi
	if [ "$GF_UDP" != "12" ]; then
		udp_extra_post="    meta mark & $DESYNC_MARK == 0 udp dport { $GF_UDP } ct original packets 1-$PKT_UDP_OUT ct mark set ct mark | $DESYNC_MARK meta mark set meta mark | $DESYNC_MARK_POSTNAT queue num $QNUM bypass"$'\n'
		udp_extra_pre="    meta mark & $DESYNC_MARK == 0 udp sport { $GF_UDP } ct reply packets 1-$PKT_UDP_IN ct mark set ct mark | $DESYNC_MARK queue num $QNUM bypass"$'\n'
	fi

	nft delete table inet "$NFT_TABLE" 2>/dev/null || true

	if ! nft -f - <<EOF
table inet $NFT_TABLE {
  chain postrouting {
    type filter hook postrouting priority 101; policy accept;
    meta mark & $DESYNC_MARK == 0 tcp dport { $TCP_BASE_PORTS } ct original packets 1-$PKT_TCP_OUT ct mark set ct mark | $DESYNC_MARK meta mark set meta mark | $DESYNC_MARK_POSTNAT queue num $QNUM bypass
${tcp_extra_post}    meta mark & $DESYNC_MARK == 0 udp dport { $UDP_BASE_PORTS } ct original packets 1-$PKT_UDP_OUT ct mark set ct mark | $DESYNC_MARK meta mark set meta mark | $DESYNC_MARK_POSTNAT queue num $QNUM bypass
${udp_extra_post}  }
  chain prerouting {
    type filter hook prerouting priority -101; policy accept;
    icmp type time-exceeded ct state invalid drop
    icmp type time-exceeded ct mark & $DESYNC_MARK != 0 drop
    icmpv6 type time-exceeded ct state invalid drop
    icmpv6 type time-exceeded ct mark & $DESYNC_MARK != 0 drop
    meta mark & $DESYNC_MARK == 0 tcp sport { $TCP_BASE_PORTS } ct reply packets 1-$PKT_TCP_IN ct mark set ct mark | $DESYNC_MARK queue num $QNUM bypass
${tcp_extra_pre}    meta mark & $DESYNC_MARK == 0 udp sport { $UDP_BASE_PORTS } ct reply packets 1-$PKT_UDP_IN ct mark set ct mark | $DESYNC_MARK queue num $QNUM bypass
${udp_extra_pre}  }
  chain output_predefrag {
    type filter hook output priority -401; policy accept;
    meta mark & $DESYNC_MARK != 0 notrack
  }
}
EOF
	then
		print_red "[ERROR] Не удалось применить правила nftables (table inet $NFT_TABLE)."
		return 1
	fi

	sysctl -q -w net.netfilter.nf_conntrack_tcp_be_liberal=1 >/dev/null 2>&1 || true
	return 0
}

fw_cleanup() {
	nft delete table inet "$NFT_TABLE" 2>/dev/null || true
	return 0
}

# ----------------------------- IPSet ----------------------------------------

ipset_status() {
	local f="$LISTS/ipset-all.txt"
	if [ ! -f "$f" ]; then
		echo "none"
		return
	fi
	if ! grep -q '[^[:space:]]' "$f"; then
		echo "any"
		return
	fi
	if grep -qF '203.0.113.113/32' "$f"; then
		echo "none"
		return
	fi
	echo "loaded"
}

# Single toggle like service.bat :ipset_switch
# loaded -> none (current list becomes backup), none -> any, any -> loaded (restore backup)
ipset_toggle() {
	case "$(ipset_status)" in
		loaded) ipset_set_mode none ;;
		none)   ipset_set_mode any ;;
		any)    ipset_set_mode loaded ;;
	esac
}

# ipset_set_mode <any|none|loaded>
# Backup semantics: lists/ipset-all.txt.backup always keeps the last loaded list
# (the backup is copied, not consumed, so it survives switching modes).
ipset_set_mode() {
	local target="$1"
	local list="$LISTS/ipset-all.txt"
	local backup="$list.backup"
	local status
	case "$target" in any|none|loaded) ;; *) return 1 ;; esac
	mkdir -p "$LISTS" || return 1
	status="$(ipset_status)"
	[ "$status" = "$target" ] && return 0

	case "$target" in
		any)
			if [ "$status" = "loaded" ]; then
				cp -f "$list" "$backup" || return 1
			fi
			: > "$list" || return 1
			;;
		none)
			if [ "$status" = "loaded" ]; then
				cp -f "$list" "$backup" || return 1
			fi
			printf '203.0.113.113/32\n' > "$list" || return 1
			;;
		loaded)
			if [ -s "$backup" ] && ! grep -qF '203.0.113.113/32' "$backup"; then
				cp -f "$backup" "$list" || return 1
			else
				print_red "Error: no backup to restore. Update list from service menu first"
				return 1
			fi
			;;
	esac
	[ "$(ipset_status)" = "$target" ]
}

validate_ipset_file() {
	local f="$1"
	[ -s "$f" ] || return 1
	grep -q '<html' "$f" && return 1
	grep -Eq '^[0-9a-fA-F:.]+(/[0-9]+)?([[:space:]]|$)' "$f"
}

# Test mode backup/restore (separate from ipset-all.txt.backup), like test zapret.ps1
test_ipset_save_any() {
	local list="$LISTS/ipset-all.txt"
	local backup="$LISTS/ipset-all.test-backup.txt"
	if [ -f "$list" ]; then
		cp -f "$list" "$backup"
	else
		: > "$backup"
	fi
	: > "$list"
	: > "$ROOT/ipset_switched.flag"
}

test_ipset_restore() {
	local list="$LISTS/ipset-all.txt"
	local backup="$LISTS/ipset-all.test-backup.txt"
	if [ -f "$backup" ]; then
		mv -f "$backup" "$list"
	fi
	rm -f "$ROOT/ipset_switched.flag"
}

# ----------------------------- helpers --------------------------------------

# Print shell command for a strategy (used by zqpretctl show / tests logs)
# build_full_cmd <strategy> <array_name>
build_full_cmd() {
	local strategy="$1"
	local -n _full="$2"
	local -a args=()
	build_nfqws_args "$strategy" args || return 1
	_full=("$NFQWS2" --chdir="$ROOT" --qnum="$QNUM" --fwmark="$FW_MARK" "${args[@]}")
	return 0
}

# ----------------------------- runtime helpers -------------------------------

# True if PID exists and is not a zombie
process_alive() {
	local pid="$1" st=""
	[ -n "$pid" ] || return 1
	[ -r "/proc/$pid/stat" ] || return 1
	st="$(awk '{print $3}' "/proc/$pid/stat" 2>/dev/null)"
	[ -n "$st" ] && [ "$st" != "Z" ]
}

# Print the nfqws2 PID stored in the pidfile if that process is alive
pidfile_pid() {
	local pid=""
	[ -f "$PIDFILE" ] || return 1
	IFS= read -r pid < "$PIDFILE" || true
	pid="${pid//[^0-9]/}"
	[ -n "$pid" ] || return 1
	if [ -r "/proc/$pid/cmdline" ]; then
		local cmd
		cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)"
		case "$cmd" in
			*"$ROOT/bin/nfqws2"*|*nfqws2*) printf '%s\n' "$pid"; return 0 ;;
		esac
	fi
	return 1
}

# List processes of THIS installation (nfqws2 started with --chdir=$ROOT)
list_nfqws_pids() {
	local p cmd pid
	for p in /proc/[0-9]*; do
		pid="${p#/proc/}"
		cmd="$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)" || continue
		case "$cmd" in
			"$NFQWS2 --chdir=$ROOT "*|"$NFQWS2 --chdir=$ROOT")
				printf '%s\n' "$pid"
				;;
		esac
	done
}

# Stop standalone nfqws2 processes of this installation (and clean pidfile)
stop_nfqws_processes() {
	local quiet="${1:-0}"
	local -a pids=()
	local pid i=0
	mapfile -t pids < <(list_nfqws_pids)
	if [ "${#pids[@]}" -eq 0 ]; then
		rm -f "$PIDFILE" 2>/dev/null || true
		return 1
	fi
	kill -TERM "${pids[@]}" 2>/dev/null || true
	while [ "$i" -lt 20 ]; do
		local alive=0
		for pid in "${pids[@]}"; do
			kill -0 "$pid" 2>/dev/null && alive=1
		done
		[ "$alive" -eq 0 ] && break
		sleep 0.1
		i=$((i + 1))
	done
	for pid in "${pids[@]}"; do
		kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null || true
	done
	rm -f "$PIDFILE" 2>/dev/null || true
	[ "$quiet" = "1" ] || print_dim "Процессы nfqws2 остановлены: ${pids[*]}"
	return 0
}

ensure_runtime_dir() {
	mkdir -p "$RUNTIME_DIR" 2>/dev/null
}

# Is the systemd unit installed as a file?
service_unit_installed() {
	[ -f "$UNIT_PATH" ]
}

# Is systemd usable right now?
systemd_available() {
	[ -d /run/systemd/system ] && have systemctl
}

service_is_active() {
	service_unit_installed && systemd_available && systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null
}

# systemd may be absent (container/chroot); fall back to standalone
service_mode_available() {
	service_unit_installed && systemd_available
}
