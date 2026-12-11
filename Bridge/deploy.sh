#!/bin/sh
# Installs or updates the bridge on the Pi. Usage: Bridge/deploy.sh [user@host]
set -e
HOST=${1:-pi@lumitree.local}
DIR=$(cd "$(dirname "$0")" && pwd)
ssh "$HOST" 'dpkg -s python3-bleak python3-aiohttp >/dev/null 2>&1 || { sudo apt-get update -q && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q python3-bleak python3-aiohttp; }; sudo install -d -o pi -g pi /opt/lumitree'
scp -q "$DIR/lumitree_bridge.py" "$DIR/hue.py" "$DIR/scenes.json" "$DIR/index.html" "$HOST:/opt/lumitree/"
scp -q "$DIR/lumitree-bridge.service" "$HOST:/tmp/lumitree-bridge.service"
ssh "$HOST" 'sudo install -m 644 /tmp/lumitree-bridge.service /etc/systemd/system/ && sudo systemctl daemon-reload && sudo systemctl enable -q lumitree-bridge && sudo systemctl restart lumitree-bridge && sleep 3 && systemctl is-active lumitree-bridge'
