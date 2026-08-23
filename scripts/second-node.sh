#!/usr/bin/env bash
# Sets up a second phone as a support node for the main one: an external
# watchdog, a second way into the LAN, and a redundant DNS resolver.
#
# The three jobs are deliberately the ones the main server cannot do for
# itself. Nothing here holds state worth backing up: if this phone dies you
# lose the alerts, not the data.
#
#   NODE_HOST=172.16.42.1 PRIMARY_HOST=100.117.193.43 \
#   NTFY_TOPIC=your-topic ./scripts/second-node.sh
#
# NTFY_TOPIC is the only thing you must choose: pick something unguessable,
# subscribe to it in the ntfy app, and anyone who knows it can read your
# alerts.
set -u

NODE="${NODE_HOST:-172.16.42.1}"
PRIMARY="${PRIMARY_HOST:-}"
USER_NAME="${NODE_USER:-fernando}"
KEY="${NODE_KEY:-$HOME/.ssh/homelab_s10}"
TOPIC="${NTFY_TOPIC:-}"
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no -i "$KEY")

[ -n "$TOPIC" ] || { echo "set NTFY_TOPIC first (see the header)"; exit 1; }
node() { timeout "${2:-120}" ssh "${SSH_OPTS[@]}" "$USER_NAME@$NODE" "$1"; }

echo "== 1/3  watchdog =="
# The main server cannot report its own death. This is the only job that has to
# live on a different machine, which is the whole reason this node exists.
node "sudo apk add curl >/dev/null 2>&1 || { echo 'apk add curl failed'; exit 1; }
cat <<'WATCH' | sudo tee /usr/local/bin/watch-primary >/dev/null
#!/bin/sh
# Alerts once per outage, not once per minute: the marker file is the state.
TARGET=\"\${TARGET:-$PRIMARY}\"
TOPIC=\"$TOPIC\"
MARK=/run/primary-down
if curl -sf -m 12 -o /dev/null \"http://\$TARGET:8080\"; then
	if [ -f \"\$MARK\" ]; then
		curl -sf -m 20 -d 'primary is back' \"https://ntfy.sh/\$TOPIC\" >/dev/null
		rm -f \"\$MARK\"
	fi
else
	if [ ! -f \"\$MARK\" ]; then
		curl -sf -m 20 -H 'Priority: high' -d 'primary is DOWN' \"https://ntfy.sh/\$TOPIC\" >/dev/null
		touch \"\$MARK\"
	fi
fi
exit 0
WATCH
sudo chmod 755 /usr/local/bin/watch-primary
echo '* * * * * /usr/local/bin/watch-primary' | sudo tee /etc/crontabs/root >/dev/null
sudo rc-update add crond default >/dev/null 2>&1
sudo rc-service crond restart >/dev/null 2>&1
echo watchdog ok"

echo "== 2/3  tailscale =="
# A second door into the LAN. When the main phone locks up, this is how you
# reach the network without being at home.
node "sudo apk update >/dev/null 2>&1; sudo apk add tailscale >/dev/null 2>&1
sudo rc-update add tailscale default >/dev/null 2>&1
sudo rc-service tailscale start >/dev/null 2>&1
sleep 5
sudo tailscale up --hostname=\"\$(hostname)\" --accept-dns=false 2>&1 | tail -3"
echo "   (if tailscaled will not stay up, its packaged service uses"
echo "    supervise-daemon; see ports/samsung-j3xlte/services/tailscaled)"

echo "== 3/3  adguard =="
# Copied from the primary rather than configured from scratch: identical
# blocklists are what makes a second resolver safe. See the README section
# "Optional: a second DNS node" for why.
node "sudo apk update >/dev/null 2>&1; sudo apk add adguardhome >/dev/null 2>&1
sudo rc-update add adguardhome default >/dev/null 2>&1
echo adguard installed"
echo "   (on a pre-4.3 kernel the packaged service dies on ambient"
echo "    capabilities; see ports/samsung-j3xlte/services/adguardhome)"

if [ -n "$PRIMARY" ]; then
	echo "-- copying AdGuardHome.yaml from the primary"
	timeout 60 ssh "${SSH_OPTS[@]}" "$USER_NAME@$PRIMARY" \
		'sudo cat /var/lib/adguardhome/AdGuardHome.yaml' > /tmp/ag.yaml 2>/dev/null
	if [ -s /tmp/ag.yaml ]; then
		timeout 60 scp "${SSH_OPTS[@]}" /tmp/ag.yaml "$USER_NAME@$NODE:/tmp/ag.yaml" >/dev/null
		node "sudo rc-service adguardhome stop >/dev/null 2>&1
		sudo cp /tmp/ag.yaml /var/lib/adguardhome/AdGuardHome.yaml
		sudo chown \"\$(stat -c '%U:%G' /var/lib/adguardhome)\" /var/lib/adguardhome/AdGuardHome.yaml
		sudo chmod 600 /var/lib/adguardhome/AdGuardHome.yaml
		sudo rc-service adguardhome start
		sleep 3; rc-service adguardhome status | head -1"
		rm -f /tmp/ag.yaml
	else
		echo "   (could not read the primary's config; run the wizard on this node instead)"
	fi
fi

echo
echo "done. verify:"
echo "  dig @<node-ip> doubleclick.net +short     # 0.0.0.0"
echo "  then set the node as secondary DNS in the router"
