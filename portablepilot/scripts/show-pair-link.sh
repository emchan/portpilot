#!/bin/sh
# PortablePilot: render the OpenCode pairing link (text + QR) on tty1.
# Starts at boot (After=getty.target), replaces the login prompt, waits for
# opencode-pair to produce a link, and renders a QR code when it arrives.
LINK_FILE=/persist/opencode-pair.txt
TTY=/dev/tty1
export TERM=linux

systemctl stop getty@tty1.service 2>/dev/null || true
exec > "$TTY"   # stderr stays on serial for sh -x tracing
chvt 1 2>/dev/null || true

header() {
  printf 'PortablePilot - OpenCode remote pairing\n'
  printf '=======================================\n\n'
}

diagnostics() {
  printf '[pairing did not produce a link - diagnostics]\n\n'
  [ -f "$LINK_FILE" ] && { printf -- '--- %s ---\n' "$LINK_FILE"; cat "$LINK_FILE"; printf '\n'; }
  printf -- '--- journalctl -u opencode-pair -b (tail) ---\n'
  journalctl -u opencode-pair -b --no-pager 2>/dev/null | tail -15
  printf -- '\n--- DNS / network ---\n'
  ls -l /etc/resolv.conf 2>&1
  resolvectl status 2>&1 | sed -n '1,14p'
  printf 'getent opentunnel.xyz: '; getent hosts opentunnel.xyz 2>&1 | head -2 || echo FAIL
  ip -br addr 2>&1 | head -5
  printf 'routes: '; ip route 2>&1 | head -3 | tr '\n' '|'; printf '\n'
}

header
printf 'Waiting for pairing link...\n\n'

waited=0
showed_diag=0
while true; do
  URL=$(grep -Eo 'https?://[^[:space:]]+' "$LINK_FILE" 2>/dev/null | head -1)
  [ -n "$URL" ] && break

  waited=$((waited + 1))
  printf '\rWaiting for pairing link... (%ss)   ' "$waited"

  # Periodic journal peek so long waits are never silent
  if [ $((waited % 30)) -eq 0 ]; then
    printf '\n'
    journalctl -u opencode-pair -b --no-pager 2>/dev/null | tail -3
  fi

  # Once the pair unit has finished without a link, show diagnostics (once)
  if [ "$waited" -ge 10 ] && ! systemctl is-active --quiet opencode-pair.service 2>/dev/null; then
    if [ "$showed_diag" -eq0 ]; then
      showed_diag=1
      printf "\033c"; sleep 1
      header
      diagnostics
      printf '\nStill waiting for a pairing link...\n'
    fi
  fi
  sleep 1
done

# Clear the console (belt and suspenders: RIS + ED + clear(1)).
printf "\033c"
clear 2>/dev/null || true
printf "\033[2J\033[H"
sleep 1
header
# qrencode's ANSIUTF8 output is broken when stdout is a tty (0 bytes);
# render to a file first, then cat it to the console.
QR_TMP=$(mktemp)
if qrencode -t ANSIUTF8 -o "$QR_TMP" "$URL" && [ -s "$QR_TMP" ]; then
  cat "$QR_TMP"
  printf '\n'
  printf '%s\n' "$URL"
  printf '\nScan the QR code or open the link (one-time pairing).\n'
else
  # Fallback: OpenCode's own pair output already contains an ASCII QR + link.
  printf '[qrencode unavailable - showing OpenCode output]\n\n'
  cat "$LINK_FILE"
  printf '\nScan the QR code or open the link (one-time pairing).\n'
fi
rm -f "$QR_TMP"
# Footer title: guaranteed visible even if the top of the screen scrolled.
printf '\nPortablePilot - OpenCode remote pairing\n'
