#!/usr/bin/env bash
# Wraps i3status and prepends two blocks to the bar:
#
# 1. Live wifi traffic: how fast data is moving right now.
#    Linux counts total bytes received/sent per interface in
#      /sys/class/net/<iface>/statistics/{rx,tx}_bytes
#    Each time i3status prints a line (every `interval` seconds), we read those
#    counters, subtract the previous reading, divide by elapsed time.
#
# 2. Click-to-test speedtest: clicking it runs one speedtest-cli test
#    (~250 MB of data at ~130 Mbps) and shows the result until the next click.
#    i3bar sends click events as JSON lines on our stdin.

IFACE=wlp0s20f3
STATS=/sys/class/net/$IFACE/statistics

# Speedtest state, one line: "running" | "done <down> <up> <epoch>" | "failed <epoch>"
STATE=${XDG_RUNTIME_DIR:-/tmp}/i3-speedtest
rm -f "$STATE"   # a test from a previous run is dead; start clean

# bytes/sec -> megabits/sec, e.g. "12.40 Mbps" (1 byte = 8 bits, 1 Mbit = 1,000,000 bits)
human() {
    awk -v b="$1" 'BEGIN { printf "%.2f Mbps", b * 8 / 1000000 }'
}

read_counters() {
    rx=$(cat "$STATS/rx_bytes" 2>/dev/null || echo 0)
    tx=$(cat "$STATS/tx_bytes" 2>/dev/null || echo 0)
    now=$(date +%s.%N)
}

# Ask i3status (our child) to print a fresh line now instead of waiting 5s.
refresh() { pkill -USR1 -P $$ -x i3status; }

run_speedtest() {
    echo running > "$STATE"
    refresh
    # --simple prints "Download: 133.80 Mbit/s" and "Upload: 26.50 Mbit/s"
    if out=$(speedtest-cli --secure --simple 2>/dev/null); then
        down=$(awk '/^Download:/ { print $2 }' <<< "$out")
        up=$(awk '/^Upload:/ { print $2 }' <<< "$out")
        echo "done $down $up $(date +%s)" > "$STATE"
    else
        echo "failed $(date +%s)" > "$STATE"
    fi
    refresh
}

speedtest_text() {
    local status down up
    read -r status down up _ < "$STATE" 2>/dev/null
    case $status in
        running) echo "speedtest: testing…" ;;
        done)    echo "test: ↓ $down ↑ $up Mbps" ;;
        failed)  echo "speedtest: failed" ;;
        *)       echo "speedtest: click" ;;
    esac
}

# Click listener, in the background. i3bar writes one JSON object per click,
# e.g. {"name":"speedtest","button":1,...}. Ignore clicks while a test runs.
# bash gives background jobs /dev/null as stdin, so hand ours over via fd 3.
exec 3<&0
while read -r click <&3; do
    if [[ $click == *'"name":"speedtest"'* ]]; then
        read -r status _ < "$STATE" 2>/dev/null
        if [[ $status != running ]]; then
            echo running > "$STATE"   # mark now, so a double-click can't start two tests
            run_speedtest &
        fi
    fi
done &

read_counters
prev_rx=$rx prev_tx=$tx prev_t=$now

# i3status speaks the i3bar JSON protocol:
#   line 1: {"version":1}   line 2: [   line 3: [ ...first status... ]
#   then:   ,[ ...status... ]  forever.
# Its stdin is /dev/null so clicks only reach the listener above.
i3status -c ~/.config/i3status/config < /dev/null | {
    read -r _ && echo '{"version":1,"click_events":true}'   # replace header to enable clicks
    read -r line && echo "$line"                             # opening [
    while read -r line; do
        read_counters
        dt=$(awk -v a="$now" -v b="$prev_t" 'BEGIN { d = a - b; print (d > 0 ? d : 1) }')
        down=$(awk -v a="$rx" -v b="$prev_rx" -v d="$dt" 'BEGIN { print (a - b) / d }')
        up=$(awk   -v a="$tx" -v b="$prev_tx" -v d="$dt" 'BEGIN { print (a - b) / d }')
        prev_rx=$rx prev_tx=$tx prev_t=$now

        if [[ -d $STATS ]] && [[ $(cat /sys/class/net/$IFACE/operstate) == up ]]; then
            text="↓ $(human "$down") ↑ $(human "$up")"
        else
            text="↓ - ↑ -"
        fi

        # Strip the leading "," (if any) and "[", then prepend our blocks.
        prefix=""
        [[ $line == ,* ]] && prefix="," && line=${line#,}
        line=${line#[}
        echo "${prefix}[{\"name\":\"netspeed\",\"full_text\":\"$text\"},{\"name\":\"speedtest\",\"full_text\":\"$(speedtest_text)\"},$line" || exit 1
    done
}
