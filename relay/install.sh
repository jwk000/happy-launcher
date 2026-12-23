#!/usr/bin/env bash
set -euo pipefail
# Run as root from the uploaded relay directory. Never prints credential values.
command -v python3.11 >/dev/null
if [ ! -f /etc/happy-launcher-relay/private-key.pem ]; then
    : "${HAPPY_RELAY_IP:?Set HAPPY_RELAY_IP to the server IP for the initial certificate}"
    relay_ip="$(python3.11 -c 'import ipaddress, sys; print(ipaddress.ip_address(sys.argv[1]))' "$HAPPY_RELAY_IP")"
fi
id happy-relay >/dev/null 2>&1 || useradd --system --no-create-home --shell /sbin/nologin happy-relay
install -d -m 755 /opt/happy-launcher-relay
install -d -m 750 -o root -g happy-relay /etc/happy-launcher-relay
install -m 644 server.py /opt/happy-launcher-relay/server.py
if [ ! -f /etc/happy-launcher-relay/relay.env ]; then
    umask 077
    python3.11 - <<'PY'
import secrets
from pathlib import Path
Path('/etc/happy-launcher-relay/relay.env').write_text('HAPPY_RELAY_TOKEN=' + secrets.token_hex(32) + '\n')
PY
fi
if [ ! -f /etc/happy-launcher-relay/private-key.pem ]; then
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 365 -subj /CN=HappyLauncher-Relay \
      -addext "subjectAltName=IP:$relay_ip" -keyout /etc/happy-launcher-relay/private-key.pem \
      -out /etc/happy-launcher-relay/certificate.pem 2>/dev/null
fi
chown root:happy-relay /etc/happy-launcher-relay/private-key.pem /etc/happy-launcher-relay/certificate.pem
chmod 640 /etc/happy-launcher-relay/private-key.pem /etc/happy-launcher-relay/certificate.pem
chmod 600 /etc/happy-launcher-relay/relay.env
install -m 644 happy-launcher-relay.service /etc/systemd/system/happy-launcher-relay.service
systemctl daemon-reload
systemctl enable --now happy-launcher-relay
systemctl restart happy-launcher-relay
systemctl is-active happy-launcher-relay
