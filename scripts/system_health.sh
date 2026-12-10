#!/usr/bin/env bash
#
# system_health.sh - health check for Linux servers.
# Exit codes: 0 healthy, 1 warning, 2 critical, 3 usage error.
set -euo pipefail
export LC_ALL=C

CPU_THRESHOLD=90
MEM_THRESHOLD=85
DISK_THRESHOLD=80
CRIT_THRESHOLD=95
LOG_FILE="health_log.txt"
MAX_LOG_KB=1024
KEEP_LOGS=5
EXCLUDE_REGEX=""
JSON=false
STATUS=0
ALERTS=()
DISK_MOUNTS=()
DISK_PCTS=()
TOP_PROCS=()

usage() {
  cat << 'USAGE'
Usage: system_health.sh [options]

Checks CPU, memory, disk usage, load average and the top 5 processes by memory.
Appends one timestamped entry to a log file and rotates it when it grows too big.

Options:
  --cpu N         warning threshold for CPU usage in percent   (default 90)
  --mem N         warning threshold for memory usage in percent (default 85)
  --disk N        warning threshold for disk usage in percent   (default 80)
  --crit N        critical threshold for any metric in percent  (default 95)
  --log FILE      log file to append to                         (default health_log.txt)
  --max-size KB   rotate the log when it exceeds this size      (default 1024)
  --exclude RE    ignore mount points matching this regex, e.g. '^/mnt/c'
  --json          print and log JSON instead of text
  -h, --help      show this help

Exit codes:
  0 healthy, 1 warning, 2 critical, 3 usage error
USAGE
}

die() {
  echo "Error: $*" >&2
  exit 3
}

require_number() {
  local name=$1 value=$2 min=$3 max=$4
  if ! [[ $value =~ ^[0-9]+$ ]] || (( 10#$value < min || 10#$value > max )); then
    die "$name must be a whole number between $min and $max (got '$value')"
  fi
}

while (( $# > 0 )); do
  case $1 in
    -h|--help)
      usage
      exit 0
      ;;
    --json)
      JSON=true
      shift
      ;;
    --cpu|--mem|--disk|--crit|--max-size|--log|--exclude)
      (( $# >= 2 )) || die "option $1 requires a value"
      opt=$1
      val=$2
      shift 2
      case $opt in
        --cpu)      require_number "$opt" "$val" 1 100; CPU_THRESHOLD=$((10#$val)) ;;
        --mem)      require_number "$opt" "$val" 1 100; MEM_THRESHOLD=$((10#$val)) ;;
        --disk)     require_number "$opt" "$val" 1 100; DISK_THRESHOLD=$((10#$val)) ;;
        --crit)     require_number "$opt" "$val" 1 100; CRIT_THRESHOLD=$((10#$val)) ;;
        --max-size) require_number "$opt" "$val" 1 1048576; MAX_LOG_KB=$((10#$val)) ;;
        --log)      LOG_FILE=$val ;;
        --exclude)  EXCLUDE_REGEX=$val ;;
      esac
      ;;
    *)
      die "unknown option: $1 (try --help)"
      ;;
  esac
done

# CPU usage in percent, measured over one second from /proc/stat.
cpu_usage() {
  local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
  local total1 total2 idle1 idle2 dt di
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
  sleep 1
  read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
  total1=$((u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1))
  total2=$((u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2))
  idle1=$((i1 + w1))
  idle2=$((i2 + w2))
  dt=$((total2 - total1))
  di=$((idle2 - idle1))
  if (( dt <= 0 )); then
    echo 0
  else
    echo $(( 100 * (dt - di) / dt ))
  fi
}

# Memory in use (total minus available) in percent.
mem_usage() {
  awk '/^MemTotal:/ {t=$2} /^MemAvailable:/ {a=$2} END { if (t > 0) printf "%d\n", (t - a) * 100 / t; else print 0 }' /proc/meminfo
}

collect_disks() {
  local pct mount
  DISK_MOUNTS=()
  DISK_PCTS=()
  while read -r pct mount; do
    if [[ -n $EXCLUDE_REGEX && $mount =~ $EXCLUDE_REGEX ]]; then
      continue
    fi
    DISK_MOUNTS+=("$mount")
    DISK_PCTS+=("$pct")
  done < <(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay | awk 'NR > 1 { gsub("%", "", $5); print $5, $6 }')
}

check() {
  local name=$1 value=$2 threshold=$3
  if (( value >= CRIT_THRESHOLD )); then
    ALERTS+=("[CRITICAL] $name is at ${value}% (critical threshold ${CRIT_THRESHOLD}%)")
    STATUS=2
  elif (( value >= threshold )); then
    ALERTS+=("[WARNING] $name is at ${value}% (threshold ${threshold}%)")
    if (( STATUS < 1 )); then
      STATUS=1
    fi
  fi
}

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

rotate_log() {
  local size i max_bytes=$((MAX_LOG_KB * 1024))
  if [[ ! -f $LOG_FILE ]]; then
    return 0
  fi
  size=$(stat -c %s -- "$LOG_FILE")
  if (( size < max_bytes )); then
    return 0
  fi
  for (( i = KEEP_LOGS - 1; i >= 1; i-- )); do
    if [[ -f "$LOG_FILE.$i" ]]; then
      mv -f -- "$LOG_FILE.$i" "$LOG_FILE.$((i + 1))"
    fi
  done
  mv -f -- "$LOG_FILE" "$LOG_FILE.1"
}

write_log() {
  local entry=$1 dir
  dir=$(dirname -- "$LOG_FILE")
  if mkdir -p -- "$dir" 2>/dev/null && rotate_log && { printf '%s\n' "$entry" >> "$LOG_FILE"; } 2>/dev/null; then
    :
  else
    echo "Error: cannot write log file $LOG_FILE" >&2
  fi
}

build_json() {
  local i line sep="" disks="" procs="" alerts="" pid cmd mem
  if (( ${#DISK_MOUNTS[@]} > 0 )); then
    for i in "${!DISK_MOUNTS[@]}"; do
      disks+="${sep}{\"mount\":\"$(json_escape "${DISK_MOUNTS[$i]}")\",\"used_pct\":${DISK_PCTS[$i]}}"
      sep=","
    done
  fi
  sep=""
  if (( ${#TOP_PROCS[@]} > 0 )); then
    for line in "${TOP_PROCS[@]}"; do
      read -r pid cmd mem <<< "$line"
      procs+="${sep}{\"pid\":$pid,\"command\":\"$(json_escape "$cmd")\",\"mem_pct\":$mem}"
      sep=","
    done
  fi
  sep=""
  if (( ${#ALERTS[@]} > 0 )); then
    for line in "${ALERTS[@]}"; do
      alerts+="${sep}\"$(json_escape "$line")\""
      sep=","
    done
  fi
  printf -v JSON_OUTPUT '{"timestamp":"%s","host":"%s","status":"%s","exit_code":%s,"cpu_pct":%s,"mem_pct":%s,"load_avg":{"1m":%s,"5m":%s,"15m":%s},"disks":[%s],"top_memory_processes":[%s],"alerts":[%s]}' \
    "$TIMESTAMP" "$(json_escape "$HOST_NAME")" "$STATUS_TEXT" "$STATUS" "$CPU" "$MEM" \
    "$LOAD1" "$LOAD5" "$LOAD15" "$disks" "$procs" "$alerts"
}

print_text_report() {
  local i line
  echo "=== System health: $HOST_NAME at $TIMESTAMP ==="
  printf 'CPU usage:      %s%%\n' "$CPU"
  printf 'Memory usage:   %s%%\n' "$MEM"
  printf 'Load average:   %s %s %s (1m 5m 15m)\n' "$LOAD1" "$LOAD5" "$LOAD15"
  echo "Disk usage:"
  if (( ${#DISK_MOUNTS[@]} > 0 )); then
    for i in "${!DISK_MOUNTS[@]}"; do
      printf '  %-30s %s%%\n' "${DISK_MOUNTS[$i]}" "${DISK_PCTS[$i]}"
    done
  fi
  echo "Top 5 processes by memory (PID COMMAND %MEM):"
  if (( ${#TOP_PROCS[@]} > 0 )); then
    for line in "${TOP_PROCS[@]}"; do
      echo "  $line"
    done
  fi
  echo "Status: $STATUS_TEXT"
}

text_log_line() {
  local i sep="" disks=""
  if (( ${#DISK_MOUNTS[@]} > 0 )); then
    for i in "${!DISK_MOUNTS[@]}"; do
      disks+="${sep}${DISK_MOUNTS[$i]}=${DISK_PCTS[$i]}%"
      sep=","
    done
  fi
  echo "$TIMESTAMP host=$HOST_NAME status=$STATUS_TEXT cpu=${CPU}% mem=${MEM}% load=$LOAD1,$LOAD5,$LOAD15 disks=$disks alerts=${#ALERTS[@]}"
}

# ---------- main ----------
TIMESTAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ)
HOST_NAME=$(hostname)
CPU=$(cpu_usage)
MEM=$(mem_usage)
read -r LOAD1 LOAD5 LOAD15 _ < /proc/loadavg
collect_disks
mapfile -t TOP_PROCS < <(ps -eo pid=,comm=,%mem= --sort=-%mem | sed -n '1,5p')

check "CPU usage" "$CPU" "$CPU_THRESHOLD"
check "Memory usage" "$MEM" "$MEM_THRESHOLD"
if (( ${#DISK_MOUNTS[@]} > 0 )); then
  for i in "${!DISK_MOUNTS[@]}"; do
    check "Disk ${DISK_MOUNTS[$i]}" "${DISK_PCTS[$i]}" "$DISK_THRESHOLD"
  done
fi

case $STATUS in
  0) STATUS_TEXT="OK" ;;
  1) STATUS_TEXT="WARNING" ;;
  *) STATUS_TEXT="CRITICAL" ;;
esac

if [[ $JSON == true ]]; then
  build_json
  echo "$JSON_OUTPUT"
  write_log "$JSON_OUTPUT"
  if (( ${#ALERTS[@]} > 0 )); then
    for alert in "${ALERTS[@]}"; do
      echo "$alert" >&2
    done
  fi
else
  print_text_report
  if (( ${#ALERTS[@]} > 0 )); then
    for alert in "${ALERTS[@]}"; do
      echo "$alert"
    done
  fi
  write_log "$(text_log_line)"
fi

exit "$STATUS"
