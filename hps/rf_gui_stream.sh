#!/bin/sh
set -eu
irq=$(awk '/endgame-rf-capture$/ {gsub(":", "", $1); print $1}' /proc/interrupts)
test -n "$irq"
attr=/proc/irq/$irq/smp_affinity_list
previous=$(cat "$attr")
trap 'echo "$previous" > "$attr"' EXIT
echo 1 > "$attr"
taskset -c 1 python3 /run/rf_gui_sender.py --until-stop --packed --sender-cpu 3 \
    --diagnostic-log /run/rf-gui-sessions.jsonl
