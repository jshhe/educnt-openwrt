#!/bin/sh
# educnt 后台保活与定时重认证守护进程
# 由 /etc/init.d/educnt 通过 procd 托管；修改 /etc/config/educnt 后自动重载。

uci_get() {
	uci -q get "educnt.keepalive.$1" 2>/dev/null
}

parse_uint() {
	case "$1" in
	''|*[!0-9]*)
		echo "$2"
		return
		;;
	esac
	_v=$1
	while [ "${_v#0}" != "$_v" ] && [ "${#_v}" -gt 1 ]; do
		_v=${_v#0}
	done
	echo "$_v"
}

parse_hhmm() {
	case "$1" in
	[0-9]:[0-9][0-9]|[0-9][0-9]:[0-9][0-9])
		_h=${1%:*}
		_m=${1#*:}
		_h=${_h#0}; [ -z "$_h" ] && _h=0
		_m=${_m#0}; [ -z "$_m" ] && _m=0
		if [ "$_h" -ge 0 ] && [ "$_h" -le 23 ] && [ "$_m" -ge 0 ] && [ "$_m" -le 59 ]; then
			echo $((_h * 60 + _m))
			return 0
		fi
		;;
	esac
	return 1
}

CHECK_INTERVAL=$(parse_uint "$(uci_get check_interval)" 30)
RETRY_COUNT=$(parse_uint "$(uci_get retry_count)" 5)

REAUTH_ENABLED=$(uci_get reauth_enabled)
case "$REAUTH_ENABLED" in
0|false|no|off) REAUTH_ENABLED=0 ;;
*) REAUTH_ENABLED=1 ;;
esac

REAUTH_TIME=$(uci_get reauth_time)
REAUTH_MIN=$(parse_hhmm "$REAUTH_TIME") || REAUTH_MIN=270

LAST_REAUTH=""
LAST_REAUTH_EPOCH=""
COUNT=0
CHECK_RETRY=0
SLEEP_PID=""

cleanup() {
	[ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
	exit 0
}
trap cleanup TERM INT

while true; do
	TODAY=$(date +%Y-%m-%d)
	NOW_EPOCH=$(date +%s)
	NOW_H=$(date +%H)
	NOW_M=$(date +%M)
	NOW_H=${NOW_H#0}; [ -z "$NOW_H" ] && NOW_H=0
	NOW_M=${NOW_M#0}; [ -z "$NOW_M" ] && NOW_M=0
	NOW_MIN=$((NOW_H * 60 + NOW_M))

	RAN_REAUTH=0
	if [ "$REAUTH_ENABLED" -eq 1 ]; then
		DIFF=$(((NOW_MIN - REAUTH_MIN + 1440) % 1440))
		if [ "$DIFF" -lt 30 ]; then
			NEED_REAUTH=0
			COOLDOWN_OK=0
			if [ -z "$LAST_REAUTH_EPOCH" ] || [ $((NOW_EPOCH - LAST_REAUTH_EPOCH)) -ge 3600 ]; then
				COOLDOWN_OK=1
			fi
			if [ "$COOLDOWN_OK" -eq 1 ]; then
				if [ "$NOW_MIN" -ge "$REAUTH_MIN" ]; then
					[ "$LAST_REAUTH" != "$TODAY" ] && NEED_REAUTH=1
				else
					# 跨午夜重认证窗口（例如 reauth_time=23:45，当前 00:05）
					NEED_REAUTH=1
				fi
			fi
			if [ "$NEED_REAUTH" -eq 1 ]; then
				RAN_REAUTH=1
				if /usr/bin/educnt reauth; then
					[ "$NOW_MIN" -ge "$REAUTH_MIN" ] && LAST_REAUTH="$TODAY"
					LAST_REAUTH_EPOCH="$NOW_EPOCH"
					COUNT=1
					CHECK_RETRY=0
				fi
			fi
		fi
	fi

	if [ "$RAN_REAUTH" -eq 0 ] && [ "$CHECK_INTERVAL" -gt 0 ]; then
		if [ $((COUNT % CHECK_INTERVAL)) -eq 0 ]; then
			if /usr/bin/educnt check; then
				CHECK_RETRY=0
			elif [ "$CHECK_RETRY" -lt "$RETRY_COUNT" ]; then
				# 刚开机时 WAN 可能还未拿到 IPv4，失败后 1 分钟重试
				CHECK_RETRY=$((CHECK_RETRY + 1))
				COUNT=$((CHECK_INTERVAL - 1))
			else
				CHECK_RETRY=0
			fi
		fi
		COUNT=$((COUNT + 1))
	fi

	sleep 60 &
	SLEEP_PID=$!
	wait "$SLEEP_PID"
	SLEEP_PID=""
done
