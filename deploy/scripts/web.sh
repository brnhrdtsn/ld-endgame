#!/bin/sh
set -eu
while :; do
    addr=$(ip -o -4 addr show dev eth0 scope global | awk 'NR==1{split($4,a,"/");print a[1]}')
    [ -z "$addr" ] || break
    sleep 1
done
ethtool -L eth0 rx 1 || echo 'RX queue setting unavailable'
ethtool -G eth0 rx 512 tx 512 || echo 'Ethernet ring setting unavailable'
scheme=http
set --
if [ -f /opt/endgame-boot/ethadc/ethadc_control.py ]; then
    set -- --ethadc-settings /var/lib/ld-endgame/ethadc.env
fi
if [ -f /etc/ld-endgame/dashboard.crt ] && [ -f /etc/ld-endgame/dashboard.key ]; then
    scheme=https
    set -- "$@" --tls-cert /etc/ld-endgame/dashboard.crt --tls-key /etc/ld-endgame/dashboard.key --tls-name ldendgame --tls-name ldendgame.local
fi
echo "ENDGAME_DASHBOARD ${scheme}://$addr:8080/" >/dev/console
exec python3 -m hps.audio_web --bind "$addr" --port 8080 --settings /var/lib/ld-endgame/settings.json --runtime /run/endgame-ui/playback.json "$@"
