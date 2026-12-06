#!/bin/bash
# Records the conditions of one benchmark run on THIS Mac – no sudo, changes nothing.
# Run on both Macs at the start of every run (and at the end with --end):
#
#   scripts/bench-snapshot.sh <run-name> [--end] [--seconds 20]
#
# Writes bench-runs/<run-name>-<host>-start|end.txt: Wi-Fi link (band, channel, width, MCS, rate,
# signal/noise), interfaces, ping to the router, load, CPU of DuoDisplay / Screen Sharing processes
# (top, N seconds) and their network bytes (nettop).
set -uo pipefail
RUN="${1:?run name}"; shift || true
PHASE=start; SECONDS_SAMPLE=20
while [[ $# -gt 0 ]]; do
  case "$1" in
    --end) PHASE=end ;;
    --seconds) SECONDS_SAMPLE="$2"; shift ;;
  esac
  shift
done
HOST="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
OUT_DIR="$(cd "$(dirname "$0")/.." && pwd)/bench-runs"
mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/$RUN-$HOST-$PHASE.txt"
{
  echo "# $RUN · $HOST · $PHASE · $(date '+%Y-%m-%d %H:%M:%S')"
  echo "## Wi-Fi"
  system_profiler SPAirPortDataType 2>/dev/null | sed -n '/Current Network Information:/,/Other Local Wi-Fi Networks:/p' \
    | grep -E 'PHY Mode|Channel|Signal|Transmit Rate|MCS' | sed 's/^ *//'
  echo "## Interfaces"
  for i in $(ifconfig -l); do
    st="$(ifconfig "$i" 2>/dev/null | awk '/status:/{print $2}')"
    [[ "$st" == active ]] && echo "$i active, mtu $(ifconfig "$i" | awk '/mtu/{print $NF; exit}')"
  done
  route -n get default 2>/dev/null | grep -E 'interface|gateway'
  GW="$(route -n get default 2>/dev/null | awk '/gateway/{print $2}')"
  [[ -n "$GW" ]] && { echo "## Ping router (20 × 0.25 s)"; ping -c 20 -i 0.25 -q "$GW" 2>&1 | tail -2; }
  echo "## Load"; uptime
  echo "## CPU % per process (top, ${SECONDS_SAMPLE} s, 1 s samples; DuoDisplay / Screen Sharing)"
  top -l "$SECONDS_SAMPLE" -s 1 -stats pid,command,cpu,mem 2>/dev/null \
    | grep -iE 'DuoDispla|screenshar|Screen Shar|ARDAgent|WindowServer' \
    | awk '{k=$1" "$2; s[k]+=$3; c[k]++} END {for (k in s) printf "%s avg %.1f %%\n", k, s[k]/c[k]}'
  echo "## Network bytes per process (nettop, 2 samples 5 s apart)"
  nettop -P -L 2 -s 5 -J bytes_in,bytes_out 2>/dev/null | grep -iE 'DuoDispla|screenshar|ARDAgent' || echo "(nettop: no matching process)"
} > "$OUT" 2>&1
echo "→ $OUT"
