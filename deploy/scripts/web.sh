#!/bin/sh
set -eu
ethtool -L eth0 rx 1 2>/dev/null || echo 'RX queue setting unavailable'
ethtool -G eth0 rx 512 tx 512 2>/dev/null || echo 'Ethernet ring setting unavailable'
scheme=http
set --
if [ -f /opt/endgame-boot/ethadc/ethadc_control.py ]; then
    set -- --ethadc-settings /var/lib/ld-endgame/ethadc.env
fi
host=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo ldendgame)
case "$host" in
    ''|*[!A-Za-z0-9-]*) host="ldendgame" ;;
esac
set -- "$@" --host-name "$host" --host-name "${host}.local"
if [ "$host" != "ldendgame" ]; then
    set -- "$@" --host-name ldendgame --host-name ldendgame.local
fi
if [ -f /etc/ld-endgame/dashboard.crt ] && [ -f /etc/ld-endgame/dashboard.key ]; then
    scheme=https
    set -- "$@" --tls-cert /etc/ld-endgame/dashboard.crt --tls-key /etc/ld-endgame/dashboard.key --tls-name "$host" --tls-name "${host}.local" --tls-name ldendgame --tls-name ldendgame.local
fi
addr=$(ip -o -4 addr show dev eth0 scope global 2>/dev/null | awk 'NR==1{split($4,a,"/");print a[1]}')
echo "ENDGAME_DASHBOARD ${scheme}://${addr:-0.0.0.0}:8080/" >/dev/console
exec python3 -m hps.audio_web --bind 0.0.0.0 --port 8080 --settings /var/lib/ld-endgame/settings.json --runtime /run/endgame-ui/playback.json "$@"
