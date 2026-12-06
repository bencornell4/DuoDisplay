#!/bin/bash
# Live Wi-Fi settings sweep on the sender (the Mac whose display is streamed). For each config:
# write the defaults, ask the running app to restart the stream (local.duodisplay.retune), let
# docs/bench/latency-page.html#load run on the streamed display, then summarize the app's own
# 1 s "Senden:" stats (fps, Mbit/s, encode ms, receiver-reported capture→frame latency, losses).
#
#   scripts/wifi-sweep.sh [seconds per config, default 40] [config ...]
# A config is "name:key=value,key=value", e.g. "q1-20:sender.quality=1,net.maxMbps=20".
# Values are written as -float for numbers, -bool for true/false. Afterwards the keys touched are
# restored to what they were before. Results: bench-runs/sweep-<time>.txt
set -euo pipefail
cd "$(dirname "$0")/.."
DOMAIN="${DOMAIN:-local.duodisplay.DuoDisplay}"
SECS="${1:-40}"; shift || true
WARMUP=8
OUT="bench-runs/sweep-$(date +%Y%m%d-%H%M%S).txt"
mkdir -p bench-runs

post() { swift -e 'import Foundation; DistributedNotificationCenter.default().postNotificationName(Notification.Name("local.duodisplay.retune"), object: nil, userInfo: nil, deliverImmediately: true)'; }

ORIG="$(mktemp)"   # key<TAB>value before the sweep (bash 3.2: no associative arrays)
is_bool() { [[ "$1" == net.llrc || "$1" == net.adaptive ]]; }
remember() {
  grep -q "^$1	" "$ORIG" && return
  printf '%s\t%s\n' "$1" "$(defaults read "$DOMAIN" "$1" 2>/dev/null || echo __unset__)" >> "$ORIG"
}
restore() {
  while IFS=$'\t' read -r k v; do
    if [[ "$v" == __unset__ ]]; then defaults delete "$DOMAIN" "$k" 2>/dev/null || true
    elif is_bool "$k"; then defaults write "$DOMAIN" "$k" -bool "$v"
    else defaults write "$DOMAIN" "$k" -float "$v"; fi
  done < "$ORIG"
  rm -f "$ORIG"
  post
}
trap restore EXIT

open -g -a Safari "file://$PWD/docs/bench/latency-page.html#load"
sleep 2
{ echo "# Wi-Fi sweep $(date)"; system_profiler SPAirPortDataType 2>/dev/null \
    | sed -n '/Current Network Information:/,/MCS Index/p' | grep -E "PHY|Channel|Signal|Transmit|MCS"; } | tee "$OUT"
python3 -I scripts/wifi-sweep-summary.py 0 < /dev/null | tee -a "$OUT"

for cfg in "$@"; do
  name="${cfg%%:*}"; kvs="${cfg#*:}"
  IFS=',' read -ra pairs <<< "$kvs"
  for kv in "${pairs[@]}"; do
    k="${kv%%=*}"; v="${kv#*=}"
    remember "$k"
    if is_bool "$k"; then defaults write "$DOMAIN" "$k" -bool "$v"; else defaults write "$DOMAIN" "$k" -float "$v"; fi
  done
  start="$(date '+%Y-%m-%d %H:%M:%S')"
  post
  sleep $((WARMUP + SECS))
  /usr/bin/log show --start "$start" --predicate 'subsystem == "local.duodisplay"' --style compact 2>/dev/null \
    | python3 -I scripts/wifi-sweep-summary.py "$WARMUP" "$name" | tail -n +2 | tee -a "$OUT"
done
echo "→ $OUT"
