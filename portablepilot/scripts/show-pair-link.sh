#!/bin/sh
# PortablePilot: render the OpenCode pairing link (text + QR) on tty1.
LINK_FILE=/persist/opencode-pair.txt
TTY=/dev/tty1
export TERM=linux

systemctl stop getty@tty1.service 2>/dev/null || true
exec > "$TTY" 2>&1
chvt 1 2>/dev/null || true

printf 'PortablePilot - OpenCode remote pairing\n'
printf '=======================================\n\n'

# Wait until the pair unit is no longer running, then look for a URL.
while systemctl is-active --quiet opencode-pair.service 2>/dev/null; do
  printf '\rWaiting for pairing link...   '
  sleep 1
done
# give the file a moment to flush
sleep 1

URL=$(grep -Eo 'https?://[^[:space:]]+' "$LINK_FILE" 2>/dev/null | head -1)
if [ -z "$URL" ]; then
  clear
  printf 'PortablePilot - OpenCode remote pairing\n'
  printf '=======================================\n\n'
  printf '[pairing failed - diagnostics]\n\n'
  [ -f "$LINK_FILE" ] && { printf -- '--- %s ---\n' "$LINK_FILE"; cat "$LINK_FILE"; printf '\n'; }
  printf -- '--- journalctl -u opencode-pair -b (tail) ---\n'
  journalctl -u opencode-pair -b --no-pager 2>/dev/null | tail -15
  printf -- '\n--- DNS diagnostics ---\n'
  ls -l /etc/resolv.conf 2>&1
  printf 'resolv.conf: '; cat /etc/resolv.conf 2>&1 | tr '\n' ' '; printf '\n'
  resolvectl status 2>&1 | sed -n '1,14p'
  printf 'getent opentunnel.xyz: '; getent hosts opentunnel.xyz 2>&1 | head -2 || echo FAIL
  printf 'resolvectl query: '; timeout 5 resolvectl query opentunnel.xyz 2>&1 | head -4
  printf -- '--- network ---\n'
  ip -br addr 2>&1 | head -5
  printf 'routes: '; ip route 2>&1 | head -3 | tr '\n' '|'; printf '\n'
  nmcli -t -f DEVICE,STATE device status 2>&1 | head -5
  nmcli -t -f NAME,TYPE,DEVICE con show --active 2>&1 | head -5
  printf '\nWaiting for pairing link (will update when available)...\n'
  # keep waiting in case a later run succeeds
  while [ ! -s "$LINK_FILE" ] || ! grep -Eq 'https?://' "$LINK_FILE" 2>/dev/null; do
    sleep 5
    if journalctl -u opencode-pair -b --no-pager 2>/dev/null | tail -5 | grep -q .; then
      :
    fi
  done
  URL=$(grep -Eo 'https?://[^[:space:]]+' "$LINK_FILE" 2>/dev/null | head -1)
fi

clear
printf 'PortablePilot - OpenCode remote pairing\n'
printf '=======================================\n\n'
if [ -n "$URL" ] && command -v qrencode >/dev/null 2>&1; then
  qrencode -t ANSIUTF8 "$URL" 2>/dev/null || qrencode -t ASCII "$URL" 2>/dev/null || true
  printf '\n'
fi
grep -Eo 'https?://[^[:space:]]+' "$LINK_FILE" | head -1
printf '\nScan the QR code or open the link (one-time pairing).\n'
