#!/usr/bin/env bash
# test-zapret.sh - порт utils/test zapret.ps1 (Flowseal/zapret-discord-youtube 2.0.0)
# Тестирует стратегии general*.args в двух режимах:
#   standard - HTTP/TLS1.2/TLS1.3 + ping по целям из utils/targets.txt
#   dpi      - DPI checkers (TCP 16-20KB freeze) по suite.v2.json (hyperion-cs)
# Требует root (nftables + nfqws2), curl; для dpi — jq или python3.
#
# Необязательные параметры командной строки (без них — интерактивный опрос):
#   --type <standard|dpi>
#   --configs <all|1,3,5-7|"general (ALT5),general">
#   --help
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$SCRIPT_DIR")"
export ZAPRET_ROOT="$ROOT"
export ZAPRET_NO_UPDATE_CHECK=1

# shellcheck source=../lib/common.sh
. "$ROOT/lib/common.sh"

DPI_SUITE_URL="${DPI_SUITE_URL:-https://hyperion-cs.github.io/dpi-checkers/ru/tcp-16-20/suite.v2.json}"

usage() {
	cat <<'EOF'
utils/test-zapret.sh — тесты стратегий zapret-linux

Использование:
  sudo ./utils/test-zapret.sh [--type standard|dpi] [--configs <выборка|all>]

Без --type/--configs (в терминале) параметры запрашиваются интерактивно.

  --type standard   HTTP (HTTP/1.1), TLS 1.2, TLS 1.3 + ping по utils/targets.txt
  --type dpi        DPI checkers: TCP 16-20KB freeze (POST 0..65535 байт) по целям suite.v2.json
  --configs all     Проверить все стратегии
  --configs 1,3-5   Проверить выбранные номера/диапазоны (см. zapretctl list)
  --configs "general (ALT5),general"  Проверить по именам стратегий

Переменные окружения:
  TEST_CURL_TIMEOUT (4)      таймаут curl в standard-режиме, сек
  TEST_MAX_PARALLEL (8-16)   параллельных проверок целей в standard-режиме
  MONITOR_TIMEOUT (5)        таймаут curl в dpi-режиме, сек
  MONITOR_RANGE (65536)      размер POST-диапазона в dpi-режиме, байт
  MONITOR_MAX_PARALLEL       параллельных целей в dpi-режиме
  MONITOR_HOST               проверить только указанный хост вместо списка suite

Отчёт сохраняется в: utils/test results/test_results_<дата>.txt
EOF
}

# ---------------------------------------------------------------------------
# CLI arguments
# ---------------------------------------------------------------------------

ARG_TYPE=""
ARG_CONFIGS=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		--type)
			[ "$#" -ge 2 ] || die "Не указано значение для --type"
			ARG_TYPE="$2"; shift 2 ;;
		--type=*) ARG_TYPE="${1#*=}"; shift ;;
		--configs)
			[ "$#" -ge 2 ] || die "Не указано значение для --configs"
			ARG_CONFIGS="$2"; shift 2 ;;
		--configs=*) ARG_CONFIGS="${1#*=}"; shift ;;
		-h|--help) usage; exit 0 ;;
		*) print_red "Неизвестный аргумент: $1"; echo; usage; exit 2 ;;
	esac
done

# ---------------------------------------------------------------------------
# Basic checks
# ---------------------------------------------------------------------------

if [ "$(id -u)" -ne 0 ]; then
	print_red "[ERROR] Для запуска тестов нужны права root: sudo bash $ROOT/utils/test-zapret.sh"
	exit 1
fi

if ! have curl; then
	print_red "[ERROR] curl не найден. Установите curl и повторите."
	exit 1
fi
print_green "[OK] Права root и curl найдены"

if [ ! -x "$NFQWS2" ]; then
	print_red "[ERROR] nfqws2 не найден: $NFQWS2"
	exit 1
fi

STARTED_AT="$(date '+%Y-%m-%d %H:%M:%S %:z')"
TEST_IPSET_STATUS="$(ipset_status)"
TEST_IPSET_SWITCHED=0
WORK="$(mktemp -d /tmp/zapret-test.XXXXXX)" || die "Не удалось создать временный каталог"
RESULTS_DIR="$UTILS/test results"
mkdir -p "$RESULTS_DIR"

# ---------------------------------------------------------------------------
# Strategies list
# ---------------------------------------------------------------------------

mapfile -t CFG_NAMES < <(list_strategies | sed 's/$/.args/')
# CFG_IDS = names without .args
CFG_IDS=()
for n in "${CFG_NAMES[@]}"; do CFG_IDS+=("${n%.args}"); done
if [ "${#CFG_NAMES[@]}" -eq 0 ]; then
	print_red "[ERROR] Не найдено ни одной стратегии в $STRATEGIES"
	exit 1
fi

# ---------------------------------------------------------------------------
# Runtime state & cleanup
# ---------------------------------------------------------------------------

TEST_NFQWS_PID=""
WAS_SERVICE_ACTIVE=0
WAS_STANDALONE=0
WAS_STANDALONE_STRATEGY=""

cleanup() {
	trap - EXIT INT TERM
	if [ -n "${TEST_NFQWS_PID:-}" ]; then
		kill -TERM "$TEST_NFQWS_PID" 2>/dev/null || true
		local i=0
		while process_alive "$TEST_NFQWS_PID" && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i + 1)); done
		kill -KILL "$TEST_NFQWS_PID" 2>/dev/null || true
		wait "$TEST_NFQWS_PID" 2>/dev/null || true
		TEST_NFQWS_PID=""
	fi
	stop_nfqws_processes 1 >/dev/null 2>&1 || true
	fw_cleanup >/dev/null 2>&1 || true
	# Restore ipset if it was switched for dpi tests (or leftover flag exists)
	if [ -f "$ROOT/ipset_switched.flag" ]; then
		test_ipset_restore >/dev/null 2>&1 || true
	fi
	# Restore previously running zapret
	if [ "$WAS_SERVICE_ACTIVE" = "1" ]; then
		if service_mode_available; then
			systemctl start "$SERVICE_NAME" >/dev/null 2>&1 || true
		fi
	elif [ "$WAS_STANDALONE" = "1" ] && [ -n "$WAS_STANDALONE_STRATEGY" ]; then
		"$ROOT/zapretctl" start "$WAS_STANDALONE_STRATEGY" >/dev/null 2>&1 || true
	fi
	[ -n "${WORK:-}" ] && rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Leftover ipset flag from an interrupted previous run
if [ -f "$ROOT/ipset_switched.flag" ]; then
	print_yellow "[INFO] Найден флаг переключения ipset от прошлого запуска. Восстанавливаю ipset..."
	test_ipset_restore
fi
TEST_IPSET_STATUS="$(ipset_status)"

# Remember running state so we can restore it at the end
if service_is_active; then
	WAS_SERVICE_ACTIVE=1
fi
if [ -n "$(list_nfqws_pids 2>/dev/null)" ] && [ "$WAS_SERVICE_ACTIVE" = "0" ]; then
	WAS_STANDALONE=1
	WAS_STANDALONE_STRATEGY="$(get_active_strategy 2>/dev/null || true)"
fi

# ---------------------------------------------------------------------------
# Interactive / CLI selection
# ---------------------------------------------------------------------------

if [ -z "$ARG_TYPE" ]; then
	if [ ! -t 0 ]; then
		print_red "[ERROR] В неинтерактивном режиме укажите --type standard|dpi (и, при необходимости, --configs)."
		exit 2
	fi
	while true; do
		echo
		print_cyan "Выберите тип теста:"
		echo "  [1] Стандартные тесты (HTTP/ping)"
		echo "  [2] DPI checkers (TCP 16-20 freeze)"
		read -r -p "Введите 1 или 2: " choice || exit 1
		case "$choice" in
			1) ARG_TYPE="standard"; break ;;
			2) ARG_TYPE="dpi"; break ;;
			*) print_yellow "Неверный ввод. Попробуйте снова." ;;
		esac
	done
fi
case "$ARG_TYPE" in
	standard|dpi) ;;
	*) die "Неизвестный тип теста: $ARG_TYPE (standard|dpi)" ;;
esac

# Parse config selection spec into SELECTED_INDICES
declare -a SELECTED_INDICES=()
parse_config_spec() {
	local spec="$1"
	SELECTED_INDICES=()
	local -A chosen=()
	local -a tokens=()
	local token trimmed i resolved idx start end num count="${#CFG_NAMES[@]}"
	local had_error=0
	if [[ "$spec" =~ ^[0-9,[:space:]-]+$ ]]; then
		# digits/ranges separated by commas or whitespace
		local cleaned="${spec//,/ }"
		read -r -a tokens <<< "$cleaned"
	else
		IFS=',' read -r -a tokens <<< "$spec"
	fi
	for token in "${tokens[@]}"; do
		trimmed="${token#"${token%%[![:space:]]*}"}"
		trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
		[ -n "$trimmed" ] || continue
		if [[ "$trimmed" =~ ^([0-9]+)-([0-9]+)$ ]]; then
			start=$((10#${BASH_REMATCH[1]}))
			end=$((10#${BASH_REMATCH[2]}))
			if [ "$start" -gt "$end" ]; then
				print_yellow "  [WARN] Некорректный диапазон '$trimmed' (начало > конца). Пропуск."
				had_error=1; continue
			fi
			if [ "$start" -lt 1 ] || [ "$end" -gt "$count" ]; then
				print_yellow "  [WARN] Диапазон '$trimmed' вне границ (допустимо: 1-$count). Пропуск некорректных частей."
				had_error=1
				[ "$start" -lt 1 ] && start=1
				[ "$end" -gt "$count" ] && end="$count"
			fi
			for ((i = start; i <= end; i++)); do chosen[$i]=1; done
		elif [[ "$trimmed" =~ ^[0-9]+$ ]]; then
			num=$((10#$trimmed))
			if [ "$num" -ge 1 ] && [ "$num" -le "$count" ]; then
				chosen[$num]=1
			else
				print_yellow "  [WARN] Номер '$num' вне границ (допустимо: 1-$count). Пропуск."
				had_error=1
			fi
		else
			if resolved="$(resolve_strategy "$trimmed" 2>/dev/null)"; then
				for i in "${!CFG_IDS[@]}"; do
					if [ "${CFG_IDS[$i]}" = "$resolved" ]; then
						chosen[$((i + 1))]=1
						break
					fi
				done
			else
				print_yellow "  [WARN] Неизвестная стратегия: $trimmed. Пропуск."
				had_error=1
			fi
		fi
	done
	for i in $(printf '%s\n' "${!chosen[@]}" | sort -n); do
		SELECTED_INDICES+=("$((i - 1))")
	done
	if [ "${#SELECTED_INDICES[@]}" -eq 0 ]; then
		print_yellow "Не выбрано ни одной корректной стратегии."
		return 1
	fi
	return 0
}

if [ -z "$ARG_CONFIGS" ]; then
	if [ ! -t 0 ]; then
		print_red "[ERROR] В неинтерактивном режиме укажите --configs all или список стратегий."
		exit 2
	fi
	local_mode=""
	while true; do
		echo
		print_cyan "Выберите режим тестирования:"
		echo "  [1] Все стратегии"
		echo "  [2] Выбранные стратегии"
		read -r -p "Введите 1 или 2: " mode_choice || exit 1
		case "$mode_choice" in
			1) local_mode="all"; break ;;
			2) local_mode="select"; break ;;
			*) print_yellow "Неверный ввод. Попробуйте снова." ;;
		esac
	done
	if [ "$local_mode" = "all" ]; then
		ARG_CONFIGS="all"
	else
		while true; do
			echo
			print_cyan "Доступные стратегии:"
			for i in "${!CFG_NAMES[@]}"; do
				printf '  [%2d] %s\n' "$((i + 1))" "${CFG_NAMES[$i]}"
			done
			read -r -p "Введите номера (например 1,3,5), диапазоны (2-7) или 0 для всех: " sel || exit 1
			sel="${sel#"${sel%%[![:space:]]*}"}"; sel="${sel%"${sel##*[![:space:]]}"}"
			[ "$sel" = "0" ] && { ARG_CONFIGS="all"; break; }
			[ -z "$sel" ] && { print_yellow "Пустой ввод. Попробуйте снова."; continue; }
			if parse_config_spec "$sel"; then
				picked=("${SELECTED_INDICES[@]}")
				echo "Выбрано: $(for i in "${picked[@]}"; do printf '%s ' "${CFG_NAMES[$i]}"; done)"
				break
			fi
			print_yellow "Некорректный ввод. Попробуйте снова."
		done
	fi
fi

if [ "$ARG_CONFIGS" = "all" ]; then
	SELECTED_INDICES=()
	for i in "${!CFG_NAMES[@]}"; do SELECTED_INDICES+=("$i"); done
else
	if ! parse_config_spec "$ARG_CONFIGS"; then
		die "Не удалось разобрать список стратегий: $ARG_CONFIGS"
	fi
fi

# ---------------------------------------------------------------------------
# Parameters (same env vars as the PowerShell script)
# ---------------------------------------------------------------------------

nproc_count="$(nproc 2>/dev/null || echo 4)"
default_maxpar=$((nproc_count * 2))
[ "$default_maxpar" -lt 8 ] && default_maxpar=8
[ "$default_maxpar" -gt 16 ] && default_maxpar=16

STD_CURL_TIMEOUT="${TEST_CURL_TIMEOUT:-4}"
STD_MAX_PARALLEL="${TEST_MAX_PARALLEL:-$default_maxpar}"
DPI_TIMEOUT="${MONITOR_TIMEOUT:-5}"
DPI_RANGE="${MONITOR_RANGE:-65536}"
DPI_MAX_PARALLEL="${MONITOR_MAX_PARALLEL:-$default_maxpar}"

# ---------------------------------------------------------------------------
# Helpers for tests
# ---------------------------------------------------------------------------

trim_ws() {
	local s="$1"
	s="${s#"${s%%[![:space:]]*}"}"
	s="${s%"${s##*[![:space:]]}"}"
	printf '%s' "$s"
}

round_kb() {
	awk -v b="${1:-0}" 'BEGIN { printf "%.1f", b / 1024 }'
}

# Start nfqws2 with the strategy (direct child => TEST_NFQWS_PID)
test_start_strategy() {
	local strat="$1"
	stop_nfqws_processes 1 >/dev/null 2>&1 || true
	local -a args=()
	build_nfqws_args "$strat" args || return 1
	: > "$WORK/nfqws2.log"
	"$NFQWS2" --chdir="$ROOT" --qnum="$QNUM" --fwmark="$FW_MARK" "${args[@]}" \
		</dev/null >"$WORK/nfqws2.log" 2>&1 &
	TEST_NFQWS_PID=$!
	local i=0
	while [ "$i" -lt 50 ]; do
		sleep 0.1
		i=$((i + 1))
		if ! process_alive "$TEST_NFQWS_PID"; then
			TEST_NFQWS_PID=""
			return 1
		fi
		if [ "$i" -ge 9 ]; then
			# ещё раз проверяем, что процесс не завершился (ошибка привязки очереди)
			process_alive "$TEST_NFQWS_PID" && return 0
			TEST_NFQWS_PID=""
			return 1
		fi
	done
	return 1
}

test_stop_strategy() {
	if [ -n "${TEST_NFQWS_PID:-}" ]; then
		kill -TERM "$TEST_NFQWS_PID" 2>/dev/null || true
		local i=0
		while process_alive "$TEST_NFQWS_PID" && [ "$i" -lt 20 ]; do
			sleep 0.1
			i=$((i + 1))
		done
		kill -KILL "$TEST_NFQWS_PID" 2>/dev/null || true
		wait "$TEST_NFQWS_PID" 2>/dev/null || true
		TEST_NFQWS_PID=""
	fi
}

# ---------------------------------------------------------------------------
# Standard tests (HTTP/ping)
# ---------------------------------------------------------------------------

declare -a T_NAME=() T_URL=() T_PING=()
load_targets() {
	T_NAME=(); T_URL=(); T_PING=()
	local targets_file="$UTILS/targets.txt"
	local line key val rest
	if [ -f "$targets_file" ]; then
		while IFS= read -r line || [ -n "$line" ]; do
			line="${line%$'\r'}"
			if [[ "$line" =~ ^[[:space:]]*([A-Za-z0-9_]+)[[:space:]]*=[[:space:]]*\"(.+)\"[[:space:]]*$ ]]; then
				key="${BASH_REMATCH[1]}"
				val="${BASH_REMATCH[2]}"
				if [[ "$val" == PING:* ]]; then
					rest="$(trim_ws "${val#PING:}")"
					T_NAME+=("$key"); T_URL+=(""); T_PING+=("$rest")
				else
					T_NAME+=("$key"); T_URL+=("$val")
					rest="${val#https://}"; rest="${rest#http://}"; rest="${rest%%/*}"
					T_PING+=("${rest%%:*}")
				fi
			fi
		done < "$targets_file"
	fi
	if [ "${#T_NAME[@]}" -eq 0 ]; then
		print_dim "[INFO] targets.txt отсутствует или пуст. Использую встроенный список."
		local defaults=(
			'DiscordMain|https://discord.com'
			'DiscordGateway|https://gateway.discord.gg'
			'DiscordCDN|https://cdn.discordapp.com'
			'DiscordUpdates|https://updates.discord.com'
			'YouTubeWeb|https://www.youtube.com'
			'YouTubeShort|https://youtu.be'
			'YouTubeImage|https://i.ytimg.com'
			'YouTubeVideoRedirect|https://redirector.googlevideo.com'
			'GoogleMain|https://www.google.com'
			'GoogleGstatic|https://www.gstatic.com'
			'CloudflareWeb|https://www.cloudflare.com'
			'CloudflareCDN|https://cdnjs.cloudflare.com'
			'CloudflareDNS1111|PING:1.1.1.1'
			'CloudflareDNS1001|PING:1.0.0.1'
			'GoogleDNS8888|PING:8.8.8.8'
			'GoogleDNS8844|PING:8.8.4.4'
		)
		local item
		for item in "${defaults[@]}"; do
			key="${item%%|*}"; val="${item#*|}"
			if [[ "$val" == PING:* ]]; then
				T_NAME+=("$key"); T_URL+=(""); T_PING+=("${val#PING:}")
			else
				T_NAME+=("$key"); T_URL+=("$val")
				rest="${val#https://}"; rest="${rest#http://}"; rest="${rest%%/*}"
				T_PING+=("${rest%%:*}")
			fi
		done
	else
		print_dim "[INFO] Загружены цели из targets.txt: ${#T_NAME[@]}"
	fi
	local m=10 n
	for n in "${T_NAME[@]}"; do
		[ "${#n}" -gt "$m" ] && m="${#n}"
	done
	MAX_NAME_LEN="$m"
}

# Runs one target's checks; writes single TSV line to $outfile
run_standard_target() {
	local outfile="$1" name="$2" url="$3" ping_target="$4"
	local http="" i label token rc out err errfile
	local -a labels=(HTTP TLS1.2 TLS1.3)
	local -a protos=("--http1.1" "--tlsv1.2 --tls-max 1.2" "--tlsv1.3 --tls-max 1.3")
	if [ -n "$url" ]; then
		local cto="$STD_CURL_TIMEOUT"
		[ "$cto" -gt 2 ] && cto=2
		for i in 0 1 2; do
			label="${labels[$i]}"
			# shellcheck disable=SC2086
			errfile="$outfile.err$i"
			out="$(curl -q --noproxy '*' -I -s -m "$STD_CURL_TIMEOUT" --connect-timeout "$cto" \
				-o /dev/null -w '%{http_code}' --show-error ${protos[$i]} "$url" 2>"$errfile")"
			rc=$?
			err="$(cat "$errfile" 2>/dev/null || true)"
			rm -f "$errfile"
			if [[ "$err" =~ (Could not resolve host|certificate|SSL certificate problem|self[- ]?signed|certificate verify failed|unable to get local issuer certificate) ]]; then
				token="${label}:SSL  "
			elif [ "$rc" -eq 35 ] || [[ "$err" =~ (does not support|not supported|unsupported protocol|not[[:space:]]+supported|Unrecognized option|Unknown option|unsupported option|unsupported feature|schannel) ]]; then
				token="${label}:UNSUP"
			elif [ "$rc" -eq 0 ]; then
				token="${label}:OK   "
			else
				token="${label}:ERROR"
			fi
			http+="${http:+ }$token"
		done
	fi
	local ping_result="n/a"
	if [ -n "$ping_target" ]; then
		local pout
		pout="$(ping -n -c 1 -W 1 "$ping_target" 2>/dev/null || true)"
		local ping_re='time[=<]([0-9.]+)[[:space:]]*ms'
		if [[ "$pout" =~ $ping_re ]]; then
			ping_result="$(awk -v t="${BASH_REMATCH[1]}" 'BEGIN { printf "%d ms", t + 0.5 }')"
		else
			ping_result="Timeout"
		fi
	fi
	local is_url=0
	[ -n "$url" ] && is_url=1
	printf 'T|%s|%s|%s|%s\n' "$name" "$is_url" "$http" "$ping_result" > "$outfile"
}

# Runs standard tests for one config; saves TSV results to $outfile.
run_standard_tests() {
	local outfile="$1"
	local tmpd="$WORK/std_${RANDOM}${RANDOM}"
	mkdir -p "$tmpd"
	local -a pids=()
	local i pid
	for i in "${!T_NAME[@]}"; do
		( run_standard_target "$tmpd/$i" "${T_NAME[$i]}" "${T_URL[$i]}" "${T_PING[$i]}" ) &
		pids+=("$!")
		while [ "$(jobs -rp | wc -l)" -ge "$STD_MAX_PARALLEL" ]; do
			sleep 0.02
		done
	done
	for pid in "${pids[@]}"; do
		wait "$pid" 2>/dev/null || true
	done

	: > "$outfile"
	local tag name isurl http ping line tok colored ping_color
	for i in "${!T_NAME[@]}"; do
		[ -f "$tmpd/$i" ] || continue
		IFS='|' read -r tag name isurl http ping < "$tmpd/$i" || continue
		printf 'T|%s|%s|%s|%s\n' "$name" "$isurl" "$http" "$ping" >> "$outfile"

		if [ "$isurl" = "1" ]; then
			colored=""
			for tok in $http; do
				case "$tok" in
					*UNSUP*) colored+="${C_YELLOW}${tok}${C_NC} " ;;
					*SSL*|*ERROR*) colored+="${C_RED}${tok}${C_NC} " ;;
					*) colored+="${C_GREEN}${tok}${C_NC} " ;;
				esac
			done
			if [ "$ping" = "Timeout" ]; then ping_color="$C_YELLOW"; else ping_color="$C_CYAN"; fi
			printf '  %-*s  %b| Ping: %s%s%s\n' "$MAX_NAME_LEN" "$name" "$colored" "$ping_color" "$ping" "$C_NC"
		else
			if [ "$ping" = "Timeout" ]; then ping_color="$C_RED"; else ping_color="$C_CYAN"; fi
			printf '  %-*s  Ping: %s%s%s\n' "$MAX_NAME_LEN" "$name" "$ping_color" "$ping" "$C_NC"
		fi
	done
	rm -rf "$tmpd"
}

analyze_standard_file() {
	local idx="$1" file="$2"
	local -A c=([OK]=0 [ERR]=0 [UNSUP]=0 [PingOK]=0 [PingFail]=0)
	local tag name isurl http ping tok
	while IFS='|' read -r tag name isurl http ping; do
		[ "$tag" = "T" ] || continue
		if [ "$isurl" = "1" ]; then
			for tok in $http; do
				case "$tok" in
					*UNSUP*) c[UNSUP]=$((c[UNSUP] + 1)) ;;
					*OK*) c[OK]=$((c[OK] + 1)) ;;
					*SSL*|*ERROR*) c[ERR]=$((c[ERR] + 1)) ;;
				esac
			done
		fi
		if [ "$ping" != "Timeout" ] && [ "$ping" != "n/a" ]; then
			c[PingOK]=$((c[PingOK] + 1))
		else
			c[PingFail]=$((c[PingFail] + 1))
		fi
	done < "$file"
	A_TYPE[$idx]="standard"
	A_OK[$idx]="${c[OK]}"
	A_ERR[$idx]="${c[ERR]}"
	A_UNSUP[$idx]="${c[UNSUP]}"
	A_PINGOK[$idx]="${c[PingOK]}"
	A_PINGFAIL[$idx]="${c[PingFail]}"
}

# ---------------------------------------------------------------------------
# DPI checkers tests (TCP 16-20KB freeze)
# ---------------------------------------------------------------------------

declare -a DT_ID=() DT_PROVIDER=() DT_COUNTRY=() DT_HOST=()
build_dpi_targets() {
	DT_ID=(); DT_PROVIDER=(); DT_COUNTRY=(); DT_HOST=()
	if [ -n "${MONITOR_HOST:-}" ]; then
		DT_ID+=("CUSTOM"); DT_PROVIDER+=("Custom"); DT_COUNTRY+=("💡"); DT_HOST+=("$MONITOR_HOST")
		return 0
	fi
	local json="$WORK/dpi-suite.json"
	if ! curl -fsSL --connect-timeout 5 --max-time 15 "$DPI_SUITE_URL" -o "$json"; then
		print_yellow "[WARN] Не удалось загрузить список целей DPI checkers."
		return 1
	fi
	local lines=""
	if have jq; then
		lines="$(jq -r '.[] | [.id, .provider, .country, .host] | @tsv' "$json" 2>/dev/null || true)"
	elif have python3; then
		lines="$(python3 - "$json" <<'PY' 2>/dev/null || true
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    for e in json.load(f):
        print("\t".join([str(e.get(k, '')) for k in ('id', 'provider', 'country', 'host')]))
PY
)"
	else
		print_yellow "[WARN] Для DPI-тестов нужен jq или python3."
		return 1
	fi
	local id prov country host
	while IFS=$'\t' read -r id prov country host; do
		[ -n "$host" ] || continue
		DT_ID+=("$id"); DT_PROVIDER+=("$prov"); DT_COUNTRY+=("$country"); DT_HOST+=("$host")
	done <<< "$lines"
	if [ "${#DT_HOST[@]}" -eq 0 ]; then
		print_yellow "[WARN] Список целей DPI checkers пуст."
		return 1
	fi
	return 0
}

# Runs DPI checks for one target; writes "M" metadata + "L" result lines to $outfile
run_dpi_target() {
	local outfile="$1" id="$2" provider="$3" country="$4" host="$5"
	local payload="$WORK/payload.bin"
	local range_spec="0-$((DPI_RANGE - 1))"
	local cto="$DPI_TIMEOUT"
	[ "$cto" -gt 3 ] && cto=3
	local -a labels=(HTTP TLS1.2 TLS1.3)
	local -a protos=("--http1.1" "--tlsv1.2 --tls-max 1.2" "--tlsv1.3 --tls-max 1.3")
	local i label out err rc combined text code up down time status upkb downkb
	: > "$outfile"
	printf 'M|%s|%s|%s\n' "$id" "$provider" "$country" >> "$outfile"
	for i in 0 1 2; do
		label="${labels[$i]}"
		local errfile="$outfile.err$i"
		# shellcheck disable=SC2086
		out="$(curl -q --noproxy '*' --range "$range_spec" -m "$DPI_TIMEOUT" --connect-timeout "$cto" \
			-w '%{http_code} %{size_upload} %{size_download} %{time_total}' \
			-o /dev/null -X POST --data-binary "@$payload" -s ${protos[$i]} "https://$host" 2>"$errfile")"
		rc=$?
		err="$(cat "$errfile" 2>/dev/null || true)"
		rm -f "$errfile"
		combined="$(trim_ws "${out} ${err}")"
		text="$(trim_ws "$out")"
		code="NA"; up=0; down=0; time=-1
		if [[ "$text" =~ ^([0-9]{3})[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9.]+)$ ]]; then
			code="${BASH_REMATCH[1]}"
			up="${BASH_REMATCH[2]}"
			down="${BASH_REMATCH[3]}"
			time="${BASH_REMATCH[4]}"
		elif [ "$rc" -eq 35 ] || [[ "$combined" =~ (not supported|does not support|unsupported protocol|not[[:space:]]+supported|Unrecognized option|Unknown option|unsupported option|unsupported feature|schannel|SSL) ]]; then
			code="UNSUP"
		elif [ -n "$combined" ]; then
			code="ERR"
		fi
		upkb="$(round_kb "$up")"
		downkb="$(round_kb "$down")"
		status="OK"
		if [ "$code" = "UNSUP" ]; then
			status="UNSUPPORTED"
		elif [ "$rc" -ne 0 ] || [ "$code" = "ERR" ] || [ "$code" = "NA" ]; then
			status="FAIL"
		fi
		if [ "$up" -gt 0 ] && [ "$down" -eq 0 ] && [ "$time" != "-1" ] && \
		   awk -v t="$time" -v lim="$DPI_TIMEOUT" 'BEGIN { exit !(t + 0 >= lim + 0) }' && [ "$rc" -ne 0 ]; then
			status="LIKELY_BLOCKED"
		fi
		printf 'L|%s|%s|%s|%s|%s|%s|%s|%s\n' \
			"$label" "$code" "$up" "$upkb" "$down" "$downkb" "$time" "$status" >> "$outfile"
	done
}

run_dpi_tests() {
	local outfile="$1"
	local tmpd="$WORK/dpi_${RANDOM}${RANDOM}"
	mkdir -p "$tmpd"
	head -c "$DPI_RANGE" /dev/urandom > "$WORK/payload.bin" || { print_red "Не удалось создать payload"; return 1; }
	local -a pids=()
	local i pid
	for i in "${!DT_HOST[@]}"; do
		( run_dpi_target "$tmpd/$i" "${DT_ID[$i]}" "${DT_PROVIDER[$i]}" "${DT_COUNTRY[$i]}" "${DT_HOST[$i]}" ) &
		pids+=("$!")
		while [ "$(jobs -rp | wc -l)" -ge "$DPI_MAX_PARALLEL" ]; do
			sleep 0.02
		done
	done
	for pid in "${pids[@]}"; do
		wait "$pid" 2>/dev/null || true
	done

	: > "$outfile"
	local ok=0 fail=0 unsup=0 blocked=0 any_warn=0
	local tag a b c d e f g h rest target_id target_provider target_country
	for i in "${!DT_HOST[@]}"; do
		[ -f "$tmpd/$i" ] || continue
		local target_warn=0
		local header_printed=0
		while IFS='|' read -r tag a b c d e f g h rest; do
			case "$tag" in
				M)
					target_id="$a"; target_provider="$b"; target_country="$c"
					header_printed=1
					printf '\n'
					print_cyan "=== [$target_country][$target_provider] $target_id ==="
					;;
				L)
					# a=label b=code c=up d=upkb e=down f=downkb g=time h=status
					local line
					line="[$a] code=$b buf_up=$c bytes ($d KB) buf_down=$e bytes ($f KB) time=${g}s status=$h"
					case "$h" in
						OK) print_green "$line" ;;
						UNSUPPORTED) print_yellow "$line" ;;
						FAIL) print_red "$line" ;;
						LIKELY_BLOCKED) print_yellow "$line"; target_warn=1 ;;
						*) printf '%s\n' "$line" ;;
					esac
					if [ "$h" = "LIKELY_BLOCKED" ]; then
						print_yellow "  Pattern matches 16-20KB freeze; censor likely cutting this strategy."
					fi
					case "$h" in
						OK) ok=$((ok + 1)) ;;
						FAIL) fail=$((fail + 1)) ;;
						UNSUPPORTED) unsup=$((unsup + 1)) ;;
						LIKELY_BLOCKED) blocked=$((blocked + 1)) ;;
					esac
					;;
			esac
		done < "$tmpd/$i"
		cat "$tmpd/$i" >> "$outfile"
		if [ "$header_printed" = "1" ]; then
			if [ "$target_warn" = "1" ]; then
				any_warn=1
			else
				print_green "  No 16-20KB freeze pattern for this target."
			fi
		fi
	done
	echo
	if [ "$any_warn" = "1" ]; then
		print_red "[WARNING] Обнаружено возможное блокирование DPI TCP 16-20 на части целей. Смените стратегию/SNI/IP."
	else
		print_green "[OK] Паттерн заморозки 16-20KB не обнаружен ни на одной цели."
	fi
	rm -rf "$tmpd"
	AN_DPI_OK="$ok"; AN_DPI_FAIL="$fail"; AN_DPI_UNSUP="$unsup"; AN_DPI_BLOCKED="$blocked"
}

# ---------------------------------------------------------------------------
# Main test run
# ---------------------------------------------------------------------------

MAX_NAME_LEN=10
load_targets

if [ "$ARG_TYPE" = "dpi" ]; then
	if ! build_dpi_targets; then
		die "Нет целей для DPI-тестов (проверьте интернет или задайте MONITOR_HOST)."
	fi
fi

# Stop currently running zapret instances before testing
print_dim "[INFO] Остановка работающего zapret-linux на время тестов..."
if service_is_active; then
	systemctl stop "$SERVICE_NAME" >/dev/null 2>&1 || true
fi
stop_nfqws_processes 1 >/dev/null 2>&1 || true
fw_cleanup >/dev/null 2>&1 || true

echo
print_cyan "============================================================"
print_cyan "                 ZAPRET CONFIG TESTS"
print_cyan "                 Mode: $(printf '%s' "$ARG_TYPE" | tr '[:lower:]' '[:upper:]')"
print_cyan "                 Total configs: ${#SELECTED_INDICES[@]}"
print_cyan "============================================================"
echo

# IPSet switching for accurate DPI tests (only in dpi mode)
if [ "$ARG_TYPE" = "dpi" ] && [ "$TEST_IPSET_STATUS" != "any" ]; then
	print_yellow "[WARNING] IPSet в режиме '$TEST_IPSET_STATUS'. Переключаю в 'any' для точных DPI-тестов..."
	test_ipset_save_any
	TEST_IPSET_SWITCHED=1
fi
TEST_IPSET_STATUS="$(ipset_status)"
STARTED_AT="$(date '+%Y-%m-%d %H:%M:%S %:z')"

if ! fw_apply; then
	die "Не удалось применить правила nftables для тестов."
fi

declare -A A_TYPE=() A_OK=() A_ERR=() A_UNSUP=() A_PINGOK=() A_PINGFAIL=()
declare -A A_DOK=() A_DFAIL=() A_DUNSUP=() A_DBLOCK=()
CONFIG_ORDER=()
FAILED_CONFIGS=()

TARGET_COUNT="${#T_NAME[@]}"
[ "$ARG_TYPE" = "dpi" ] && TARGET_COUNT="${#DT_HOST[@]}"

print_yellow "[WARNING] Тесты могут занять несколько минут. Пожалуйста, подождите..."
total="${#SELECTED_INDICES[@]}"
doc_num=0

for idx in "${SELECTED_INDICES[@]}"; do
	doc_num=$((doc_num + 1))
	cfg="${CFG_NAMES[$idx]}"
	strat="${CFG_IDS[$idx]}"
	echo
	print_cyan "------------------------------------------------------------"
	print_yellow "  [$doc_num/$total] $cfg"
	print_cyan "------------------------------------------------------------"

	test_stop_strategy
	echo "  > Запуск стратегии..."
	if ! test_start_strategy "$strat"; then
		FAILED_CONFIGS+=("$cfg")
		print_red "  > Стратегия не запустилась (nfqws2 не работает). Пропуск..."
		if [ -s "$WORK/nfqws2.log" ]; then
			tail -n 5 "$WORK/nfqws2.log" | sed 's/^/      /'
		fi
		continue
	fi

	result_file="$WORK/res_${idx}.txt"
	if [ "$ARG_TYPE" = "standard" ]; then
		echo "  > Выполнение тестов..."
		run_standard_tests "$result_file"
		analyze_standard_file "$idx" "$result_file"
	else
		echo "  > Выполнение DPI checkers..."
		run_dpi_tests "$result_file"
		A_TYPE[$idx]="dpi"
		A_DOK[$idx]="$AN_DPI_OK"
		A_DFAIL[$idx]="$AN_DPI_FAIL"
		A_DUNSUP[$idx]="$AN_DPI_UNSUP"
		A_DBLOCK[$idx]="$AN_DPI_BLOCKED"
	fi
	CONFIG_ORDER+=("$idx")
	test_stop_strategy
done

test_stop_strategy
fw_cleanup >/dev/null 2>&1 || true

echo
print_green "Все тесты завершены."
echo

# ---------------------------------------------------------------------------
# Analytics (console)
# ---------------------------------------------------------------------------

print_cyan "=== АНАЛИТИКА ==="
max_cfg_len=0
for idx in "${CONFIG_ORDER[@]}"; do
	[ "${#CFG_NAMES[$idx]}" -gt "$max_cfg_len" ] && max_cfg_len="${#CFG_NAMES[$idx]}"
done
for idx in "${CONFIG_ORDER[@]}"; do
	cfg="${CFG_NAMES[$idx]}"
	if [ "${A_TYPE[$idx]}" = "standard" ]; then
		printf '%s : HTTP OK: %3d, ERR: %3d, UNSUP: %3d, Ping OK: %3d, Fail: %3d\n' \
			"$cfg" "${A_OK[$idx]}" "${A_ERR[$idx]}" "${A_UNSUP[$idx]}" "${A_PINGOK[$idx]}" "${A_PINGFAIL[$idx]}"
	else
		printf '%s : OK: %3d, FAIL: %3d, UNSUP: %3d, BLOCKED: %3d\n' \
			"$cfg" "${A_DOK[$idx]}" "${A_DFAIL[$idx]}" "${A_DUNSUP[$idx]}" "${A_DBLOCK[$idx]}"
	fi
done

# Determine best strategy
BEST_IDX=""
max_score=-1
max_ping=-1
for idx in "${CONFIG_ORDER[@]}"; do
	if [ "${A_TYPE[$idx]}" = "standard" ]; then
		score="${A_OK[$idx]:-0}"
		ping_score="${A_PINGOK[$idx]:-0}"
	else
		score="${A_DOK[$idx]:-0}"
		ping_score=0
	fi
	if [ "$score" -gt "$max_score" ] || { [ "$score" -eq "$max_score" ] && [ "$ping_score" -gt "$max_ping" ]; }; then
		max_score="$score"
		max_ping="$ping_score"
		BEST_IDX="$idx"
	fi
done
if [ -n "$BEST_IDX" ]; then
	BEST_STRATEGY="${CFG_NAMES[$BEST_IDX]}"
else
	BEST_STRATEGY="none"
fi
echo
print_green "Лучшая стратегия: $BEST_STRATEGY"
echo

# ---------------------------------------------------------------------------
# Report file
# ---------------------------------------------------------------------------

date_str="$(date '+%Y-%m-%d_%H-%M-%S')"
report_file="$RESULTS_DIR/test_results_${date_str}.txt"

os_pretty="unknown"
if [ -r /etc/os-release ]; then
	# shellcheck disable=SC1091
	os_pretty="$(. /etc/os-release 2>/dev/null; printf '%s' "${PRETTY_NAME:-unknown}")"
fi
os_kernel="$(uname -r)"
curl_version="unknown"
cv="$(curl --version 2>/dev/null | head -n 1 || true)"
[[ "$cv" =~ ^curl[[:space:]]+(.+)$ ]] && curl_version="${BASH_REMATCH[1]}"

max_http_len=0
for idx in "${CONFIG_ORDER[@]}"; do
	[ "${A_TYPE[$idx]}" = "standard" ] || continue
	while IFS='|' read -r tag name isurl http ping; do
		[ "$tag" = "T" ] || continue
		[ "${#http}" -gt "$max_http_len" ] && max_http_len="${#http}"
	done < "$WORK/res_${idx}.txt"
done

{
	echo "=== ZAPRET TEST REPORT ==="
	echo "Zapret     : $VERSION"
	echo "Started    : $STARTED_AT"
	echo "Test type  : $ARG_TYPE"
	echo "IPSet      : $TEST_IPSET_STATUS"
	echo "Configs    : ${#CONFIG_ORDER[@]} of ${#CFG_NAMES[@]} tested"
	echo "Targets    : $TARGET_COUNT per config"
	echo "OS         : $os_pretty (kernel $os_kernel)"
	echo "Bash       : ${BASH_VERSION%%(*}"
	echo "curl       : $curl_version"
	echo ""
	if [ "${#FAILED_CONFIGS[@]}" -gt 0 ]; then
		echo "=== STRATEGIES THAT FAILED TO START ==="
		for f in "${FAILED_CONFIGS[@]}"; do echo "$f"; done
		echo ""
	fi
	for idx in "${CONFIG_ORDER[@]}"; do
		cfg="${CFG_NAMES[$idx]}"
		type="${A_TYPE[$idx]}"
		echo "Config: $cfg (Type: $type)"
		if [ "$type" = "standard" ]; then
			while IFS='|' read -r tag name isurl http ping; do
				[ "$tag" = "T" ] || continue
				printf '  %-*s : %-*s | Ping: %s\n' "$MAX_NAME_LEN" "$name" "$max_http_len" "$http" "$ping"
			done < "$WORK/res_${idx}.txt"
		else
			while IFS='|' read -r tag a b c d e f g h rest; do
				case "$tag" in
					M)
						if [ -n "$c" ]; then
							echo "  Target: [$c] $a ($b)"
						else
							echo "  Target: $a ($b)"
						fi
						;;
					L)
						# a=label b=code c=up d=upkb e=down f=downkb g=time h=status
						echo "    ${a}: code=${b}  up=${d} KB  down=${f} KB  time=${g}s  status=${h}"
						;;
				esac
			done < "$WORK/res_${idx}.txt"
		fi
		echo ""
	done
	echo "=== ANALYTICS ==="
	for idx in "${CONFIG_ORDER[@]}"; do
		cfg="${CFG_NAMES[$idx]}"
		if [ "${A_TYPE[$idx]}" = "standard" ]; then
			printf '%s : HTTP OK: %3d, ERR: %3d, UNSUP: %3d, Ping OK: %3d, Fail: %3d\n' \
				"$cfg" "${A_OK[$idx]}" "${A_ERR[$idx]}" "${A_UNSUP[$idx]}" "${A_PINGOK[$idx]}" "${A_PINGFAIL[$idx]}"
		else
			printf '%s : OK: %3d, FAIL: %3d, UNSUP: %3d, BLOCKED: %3d\n' \
				"$cfg" "${A_DOK[$idx]}" "${A_DFAIL[$idx]}" "${A_DUNSUP[$idx]}" "${A_DBLOCK[$idx]}"
		fi
	done
	echo "Best strategy: $BEST_STRATEGY"
} > "$report_file"

print_green "Результаты сохранены в: $report_file"

# cleanup() runs on EXIT and restores ipset / previously running zapret
exit 0
