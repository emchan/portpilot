#!/usr/bin/env bash
set -euo pipefail

# PortablePilot OpenCode auto-login setup:
# - creates the "opencode" user (idempotent)
# - installs a fresh copy of OpenCode v2
# - auto-logs in as "opencode" on tty3 at boot (systemd getty override)
# - starts "opencode" from the login shell
# - pairs the local OpenCode server for remote access (opencode pair --remote)
#
# Run as root on the target system:
#   sudo ./opencode-autologin.sh [options]

LOG_TAG="portablepilot-autologin"
AUTOLOGIN_USER="opencode"
TTY_NAME="tty3"
AUTOLOGIN_HOME="/home/${AUTOLOGIN_USER}"

log() { echo "[$LOG_TAG] $*" >&2; logger -t "$LOG_TAG" -- "$*" || true; }
die() { log "ERROR: $*"; exit 1; }

usage() {
  cat >&2 <<EOF
Usage: sudo $0 [options]

Creates the "$AUTOLOGIN_USER" user, installs OpenCode v2, enables auto-login
on /dev/$TTY_NAME, starts OpenCode from the login shell, and pairs it for
remote access.

  -y, --yes   do not ask for confirmation (non-interactive)
  -p, --purge purge an existing "$AUTOLOGIN_USER" user first
  -s, --sudo  grant "$AUTOLOGIN_USER" sudo permissions
      --ssh   install and enable openssh-server without asking
      --tty <name>  auto-login tty (default: tty3, auto-picks if a display manager uses it)
      --provision  build-time setup only (user, OpenCode binary, auto-login);
                   skips password, sudo, SSH, zswap and pairing; implies --yes
  -h, --help  show this help

Set OPENCODE_PASSWORD to assign a password without an interactive prompt.
EOF
}

ASSUME_YES=0
PURGE_USER=0
GRANT_SUDO=0
INSTALL_SSH=0
PROVISION_ONLY=0
TTY_EXPLICIT=0
while [ $# -gt 0 ]; do
  case "$1" in
    -y|--yes) ASSUME_YES=1 ;;
    -p|--purge) PURGE_USER=1 ;;
    -s|--sudo) GRANT_SUDO=1 ;;
    --ssh) INSTALL_SSH=1 ;;
    --provision) PROVISION_ONLY=1; ASSUME_YES=1 ;;
    --tty)
      [ $# -ge 2 ] || { usage; exit 1; }
      TTY_NAME="$2"; TTY_EXPLICIT=1; shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
  shift
done

[[ "$TTY_NAME" =~ ^tty[0-9]+$ ]] || die "invalid tty name: $TTY_NAME"

[ "${EUID:-$(id -u)}" -eq 0 ] || die "run as root (sudo $0)"
command -v systemctl >/dev/null 2>&1 || die "systemd (systemctl) is required"
command -v useradd >/dev/null 2>&1 || die "useradd is required"

# Run a command as the auto-login user, from its home, with a sane environment.
as_opencode() {
  (
    cd "$AUTOLOGIN_HOME"
    if command -v runuser >/dev/null 2>&1; then
      runuser -u "$AUTOLOGIN_USER" -- \
        env HOME="$AUTOLOGIN_HOME" USER="$AUTOLOGIN_USER" LOGNAME="$AUTOLOGIN_USER" "$@"
    else
      sudo -u "$AUTOLOGIN_USER" -H -- "$@"
    fi
  )
}

# ------------------------------------------------------------------ confirm
# Display managers (sddm, gdm, ...) can conflict with the getty on the VT they
# reserve, so fall back to another VT unless the tty was chosen explicitly.
resolve_tty() {
  [ "$TTY_EXPLICIT" -eq 1 ] && return 0
  local conflicts n

  conflicts="$(systemctl show display-manager.service -p Conflicts --value 2>/dev/null || true)"
  [ -n "$conflicts" ] || return 0
  printf '%s\n' "$conflicts" | grep -Fqw "getty@${TTY_NAME}.service" || return 0

  for n in 3 4 5 6; do
    if ! printf '%s\n' "$conflicts" | grep -Fqw "getty@tty${n}.service" && \
       ! systemctl is-active "getty@tty${n}.service" >/dev/null 2>&1; then
      log "display manager conflicts with getty@${TTY_NAME}.service; using tty${n} for auto-login"
      TTY_NAME="tty${n}"
      return 0
    fi
  done
  log "WARNING: display manager conflicts with getty@${TTY_NAME}.service and no free tty was found"
}

resolve_tty

confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  [ -t 0 ] || die "no terminal available for confirmation; re-run with --yes"

  log "About to:"
  log "  - create/update user '$AUTOLOGIN_USER' (purge if requested)"
  log "  - set a password and optionally grant sudo to '$AUTOLOGIN_USER'"
  log "  - install openssh-server if missing (asks first)"
  log "  - install a fresh OpenCode v2"
  log "  - enable auto-login for '$AUTOLOGIN_USER' on /dev/$TTY_NAME"
  log "  - start OpenCode from the login shell"
  log "  - configure zswap with a /zswap swap file (2x RAM)"
  log "  - run 'opencode pair --remote' (exposes the server to the internet)"

  local answer=""
  read -r -p "Continue? [y/N] " answer || true
  case "$answer" in
    [yY]|[yY][eE][sS]) ;;
    *) die "aborted" ;;
  esac
}

confirm

# ---------------------------------------------------------------- user account
is_mountpoint() {
  if command -v mountpoint >/dev/null 2>&1; then
    mountpoint -q "$1"
  elif command -v findmnt >/dev/null 2>&1; then
    findmnt -rn "$1" >/dev/null 2>&1
  else
    # Be conservative when no tool is available: assume it may be mounted.
    return 0
  fi
}

purge_user() {
  log "purging user $AUTOLOGIN_USER"

  # Stop things that may hold the user's home or processes.
  systemctl stop opencode-pair.service 2>/dev/null || true
  if command -v loginctl >/dev/null 2>&1; then
    loginctl terminate-user "$AUTOLOGIN_USER" 2>/dev/null || true
    loginctl disable-linger "$AUTOLOGIN_USER" 2>/dev/null || true
  fi
  pkill -TERM -u "$AUTOLOGIN_USER" 2>/dev/null || true
  sleep 1
  pkill -KILL -u "$AUTOLOGIN_USER" 2>/dev/null || true

  if is_mountpoint "$AUTOLOGIN_HOME"; then
    log "WARNING: $AUTOLOGIN_HOME is a mount point; keeping its files"
    userdel "$AUTOLOGIN_USER" || die "failed to remove user $AUTOLOGIN_USER"
  else
    userdel --remove "$AUTOLOGIN_USER" || die "failed to remove user $AUTOLOGIN_USER"
  fi
}

create_user() {
  local answer="n" uid_args=()

  if ! id "$AUTOLOGIN_USER" >/dev/null 2>&1; then
    # firstboot.chown's the persisted home to 1000:1000, so keep the uid stable.
    [ "$PROVISION_ONLY" -eq 1 ] && uid_args=(--uid 1000)
    log "creating user $AUTOLOGIN_USER"
    useradd "${uid_args[@]}" --create-home --shell /bin/bash --comment "OpenCode" "$AUTOLOGIN_USER"
    return 0
  fi

  log "user $AUTOLOGIN_USER already exists"
  if [ "$PROVISION_ONLY" -eq 1 ] && [ "$(id -u "$AUTOLOGIN_USER")" -ne 1000 ]; then
    log "WARNING: $AUTOLOGIN_USER has uid $(id -u "$AUTOLOGIN_USER"), but the persisted home expects 1000"
  fi
  if [ "$PURGE_USER" -eq 1 ]; then
    answer="y"
  elif [ "$ASSUME_YES" -eq 0 ] && [ -t 0 ]; then
    if is_mountpoint "$AUTOLOGIN_HOME"; then
      read -r -p "Purge it (delete user and sessions; $AUTOLOGIN_HOME is a mount point so files are kept) and recreate? [y/N] " answer || true
    else
      read -r -p "Purge it (delete user, home and running sessions) and recreate? [y/N] " answer || true
    fi
  else
    log "keeping it (use --purge to delete and recreate)"
  fi

  case "$answer" in
    [yY]|[yY][eE][sS])
      purge_user
      log "recreating user $AUTOLOGIN_USER"
      useradd "${uid_args[@]}" --create-home --shell /bin/bash --comment "OpenCode" "$AUTOLOGIN_USER"
      ;;
    *) log "keeping existing user $AUTOLOGIN_USER" ;;
  esac
}

set_user_password() {
  local pw="${OPENCODE_PASSWORD:-}" confirm_pw=""

  if [ -z "$pw" ]; then
    if [ "$ASSUME_YES" -eq 1 ] || [ ! -t 0 ]; then
      log "WARNING: OPENCODE_PASSWORD not set; password unchanged"
      return 0
    fi
    IFS= read -r -s -p "Password for $AUTOLOGIN_USER: " pw || true
    echo
    [ -n "$pw" ] || { log "WARNING: empty password; leaving it unchanged"; return 0; }
    IFS= read -r -s -p "Confirm password: " confirm_pw || true
    echo
    [ "$pw" = "$confirm_pw" ] || die "passwords do not match"
  fi

  command -v chpasswd >/dev/null 2>&1 || die "chpasswd is required to set a password"
  printf '%s:%s\n' "$AUTOLOGIN_USER" "$pw" | chpasswd || \
    die "failed to set password for $AUTOLOGIN_USER"
  log "password set for $AUTOLOGIN_USER"
}

grant_sudo() {
  local answer="n" group=""

  if [ "$GRANT_SUDO" -eq 1 ]; then
    answer="y"
  elif [ "$ASSUME_YES" -eq 0 ] && [ -t 0 ]; then
    read -r -p "Give $AUTOLOGIN_USER sudo permissions? [y/N] " answer || true
  fi

  case "$answer" in
    [yY]|[yY][eE][sS]) ;;
    *) log "sudo permissions not granted"; return 0 ;;
  esac

  for group in sudo wheel; do
    if getent group "$group" >/dev/null 2>&1; then
      usermod -aG "$group" "$AUTOLOGIN_USER"
      log "added $AUTOLOGIN_USER to the $group group (effective at next login)"
      return 0
    fi
  done
  log "WARNING: neither the sudo nor wheel group exists; sudo not granted"
}

setup_ssh() {
  local answer="n" unit=""

  if [ -x /usr/sbin/sshd ] || command -v sshd >/dev/null 2>&1; then
    log "openssh-server is already installed"
    if systemctl is-active ssh.service >/dev/null 2>&1 || \
       systemctl is-active sshd.service >/dev/null 2>&1; then
      log "ssh service is running"
    else
      log "WARNING: ssh service is not running; start it with 'systemctl enable --now ssh'"
    fi
    return 0
  fi

  if [ "$INSTALL_SSH" -eq 1 ]; then
    answer="y"
  elif [ "$ASSUME_YES" -eq 0 ] && [ -t 0 ]; then
    read -r -p "openssh-server is not installed. Install and enable it? [y/N] " answer || true
  else
    log "openssh-server not installed (use --ssh to install it)"
    return 0
  fi

  case "$answer" in
    [yY]|[yY][eE][sS]) ;;
    *) log "skipping openssh-server"; return 0 ;;
  esac

  if ! command -v apt-get >/dev/null 2>&1; then
    log "WARNING: apt-get not found; install openssh-server with your package manager"
    return 0
  fi

  log "installing openssh-server"
  apt-get update || log "WARNING: apt-get update failed"
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-server; then
    log "WARNING: failed to install openssh-server"
    return 0
  fi

  if systemctl cat ssh.service >/dev/null 2>&1; then
    unit="ssh.service"
  else
    unit="sshd.service"
  fi
  systemctl enable --now "$unit" || log "WARNING: could not enable $unit"
  log "openssh-server installed and enabled ($unit)"
}

disable_sshd() {
  local unit
  for unit in ssh.service sshd.service ssh.socket; do
    systemctl --root=/ disable "$unit" >/dev/null 2>&1 || true
  done
  log "disabled sshd"
}

create_user
if [ "$PROVISION_ONLY" -eq 1 ]; then
  # ISO defaults: known password, sudo, no sshd.
  if [ -z "${OPENCODE_PASSWORD:-}" ]; then
    OPENCODE_PASSWORD="opencode"
    log "WARNING: using the default password for $AUTOLOGIN_USER"
  fi
  set_user_password
  GRANT_SUDO=1
  grant_sudo
  disable_sshd
else
  set_user_password
  grant_sudo
  setup_ssh
fi

install -d -m 0755 "$AUTOLOGIN_HOME"
if [ "$(stat -c %u "$AUTOLOGIN_HOME")" != "$(id -u "$AUTOLOGIN_USER")" ]; then
  log "fixing ownership of $AUTOLOGIN_HOME"
  chown -R "$AUTOLOGIN_USER:" "$AUTOLOGIN_HOME"
fi

# ---------------------------------------------------- opencode executable
# Install a fresh OpenCode v2 for the auto-login user. The official installer
# writes to $HOME/.opencode/bin; expose it system-wide so the login shell finds
# it on PATH. Set OPENCODE_BIN to use a local binary instead (e.g. offline).
OPENCODE_INSTALL_DIR="$AUTOLOGIN_HOME/.opencode/bin"
OPENCODE_RUN="/usr/local/bin/opencode"

install_opencode() {
  local tmp_home version

  # Build-time provisioning bakes the binary straight into /usr/local/bin.
  if [ "$PROVISION_ONLY" -eq 1 ]; then
    install -d -m 0755 /usr/local/bin
    if [ -n "${OPENCODE_BIN:-}" ]; then
      [ -x "$OPENCODE_BIN" ] || die "OPENCODE_BIN is not executable: $OPENCODE_BIN"
      log "installing OpenCode from OPENCODE_BIN=$OPENCODE_BIN"
      install -m 0755 "$OPENCODE_BIN" "$OPENCODE_RUN"
    else
      command -v curl >/dev/null 2>&1 || die "curl is required to install OpenCode"
      command -v tar >/dev/null 2>&1 || die "tar is required to install OpenCode"
      tmp_home="$(mktemp -d)"
      log "installing a fresh OpenCode v2 into $OPENCODE_RUN"
      if ! HOME="$tmp_home" bash -c 'set -o pipefail; curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path'; then
        rm -rf "$tmp_home"
        die "OpenCode v2 install failed (set OPENCODE_BIN=/path/to/opencode to use a local binary)"
      fi
      install -m 0755 "$tmp_home/.opencode/bin/opencode" "$OPENCODE_RUN"
      rm -rf "$tmp_home"
    fi
    version="$("$OPENCODE_RUN" --version 2>/dev/null || true)"
    log "OpenCode ready: ${version:-unknown version}"
    return 0
  fi

  if [ -n "${OPENCODE_BIN:-}" ]; then
    [ -x "$OPENCODE_BIN" ] || die "OPENCODE_BIN is not executable: $OPENCODE_BIN"
    log "installing OpenCode from OPENCODE_BIN=$OPENCODE_BIN"
    install -d -m 0755 "$OPENCODE_INSTALL_DIR"
    install -m 0755 "$OPENCODE_BIN" "$OPENCODE_INSTALL_DIR/opencode"
    chown "$AUTOLOGIN_USER:" "$OPENCODE_INSTALL_DIR" "$OPENCODE_INSTALL_DIR/opencode"
  else
    command -v curl >/dev/null 2>&1 || die "curl is required to install OpenCode"
    command -v tar >/dev/null 2>&1 || die "tar is required to install OpenCode"
    log "installing a fresh OpenCode v2 for $AUTOLOGIN_USER"
    as_opencode bash -c 'set -o pipefail; curl -fsSL https://opencode.ai/v2/install | bash -s -- --no-modify-path' || \
      die "OpenCode v2 install failed (set OPENCODE_BIN=/path/to/opencode to use a local binary)"
  fi

  install -d -m 0755 /usr/local/bin
  ln -sfn "$OPENCODE_INSTALL_DIR/opencode" "$OPENCODE_RUN"

  version="$(as_opencode "$OPENCODE_RUN" --version)"
  log "OpenCode ready: ${version:-unknown version}"
}

install_opencode

# ---------------------------------------------------------- tty auto-login
AGETTY_BIN="$(command -v agetty || true)"
[ -n "$AGETTY_BIN" ] || AGETTY_BIN="/sbin/agetty"

DROPIN_DIR="/etc/systemd/system/getty@${TTY_NAME}.service.d"
install -d -m 0755 "$DROPIN_DIR"
cat > "$DROPIN_DIR/autologin.conf" <<EOF
# Managed by PortablePilot opencode-autologin.sh
[Service]
ExecStart=
ExecStart=-${AGETTY_BIN} --autologin ${AUTOLOGIN_USER} --noclear %I \$TERM
EOF

if [ "$PROVISION_ONLY" -eq 1 ]; then
  # Offline enable works in a chroot; daemon-reload does not.
  systemctl --root=/ enable "getty@${TTY_NAME}.service" >/dev/null 2>&1 || \
    log "WARNING: could not enable getty@${TTY_NAME}.service"
  systemctl --root=/ enable zswap-off.service >/dev/null 2>&1 || \
    log "WARNING: could not enable zswap-off.service"
  log "enabled auto-login for $AUTOLOGIN_USER on /dev/$TTY_NAME (zswap off)"
else
  systemctl daemon-reload
  systemctl enable "getty@${TTY_NAME}.service" >/dev/null
  log "configured auto-login for $AUTOLOGIN_USER on /dev/$TTY_NAME (effective on next boot)"
fi

# --------------------------------------------------- start OpenCode at login
# Use the first file bash actually reads for a login shell.
if [ -e "$AUTOLOGIN_HOME/.bash_profile" ]; then
  PROFILE="$AUTOLOGIN_HOME/.bash_profile"
elif [ -e "$AUTOLOGIN_HOME/.bash_login" ]; then
  PROFILE="$AUTOLOGIN_HOME/.bash_login"
else
  PROFILE="$AUTOLOGIN_HOME/.profile"
fi

log "writing OpenCode autostart to $PROFILE"
# Drop a previous managed block so condition changes take effect.
sed -i '/^# portablepilot: start opencode/,/^# portablepilot: end$/d' "$PROFILE" 2>/dev/null || true
cat >> "$PROFILE" <<'EOF'

# portablepilot: start opencode
if [ -z "${OPENCODE_STARTED:-}" ] && [ -t 0 ] && [ -t 1 ]; then
  export OPENCODE_STARTED=1
  if command -v opencode >/dev/null 2>&1; then
    exec opencode
  fi
fi
# portablepilot: end
EOF
chown "$AUTOLOGIN_USER:" "$PROFILE"

# Also install a system-wide autostart: at boot the persisted home is
# bind-mounted over /home/opencode, hiding the per-user snippet above.
install -d -m 0755 /etc/profile.d
cat > /etc/profile.d/zz-portablepilot-opencode.sh <<'EOF'
# portablepilot: start opencode for the auto-login user
if [ "$(id -un 2>/dev/null)" = "opencode" ] && [ -z "${OPENCODE_STARTED:-}" ] && [ -t 0 ] && [ -t 1 ]; then
  export OPENCODE_STARTED=1
  if command -v opencode >/dev/null 2>&1; then
    exec opencode
  fi
fi
EOF
chmod 0644 /etc/profile.d/zz-portablepilot-opencode.sh

if [ "$PROVISION_ONLY" -eq 1 ]; then
  log "provisioning complete (build-time mode)"
  exit 0
fi

# ------------------------------------------------------------------- zswap
# /zswap is the swap backing file; zswap compresses pages on their way to it.
swap_active() { awk 'NR>1 {print $1}' /proc/swaps | grep -qx "$1"; }

persist_zswap() {
  local grub=/etc/default/grub
  local backup

  if [ ! -f "$grub" ]; then
    log "WARNING: $grub not found; add zswap.enabled=1 to the kernel cmdline manually"
    return 0
  fi
  if grep -q 'zswap\.enabled=1' "$grub"; then
    log "zswap.enabled=1 already present in $grub"
    return 0
  fi

  backup="${grub}.bak.$(date +%Y%m%d%H%M%S)"
  cp -a "$grub" "$backup"
  if grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=' "$grub"; then
    sed -i '/^GRUB_CMDLINE_LINUX_DEFAULT=/ s/"$/ zswap.enabled=1"/' "$grub"
  else
    echo 'GRUB_CMDLINE_LINUX_DEFAULT="zswap.enabled=1"' >> "$grub"
  fi
  log "added zswap.enabled=1 to $grub (backup: $backup)"

  if command -v update-grub >/dev/null 2>&1; then
    update-grub >/dev/null || log "WARNING: update-grub failed"
  elif command -v grub-mkconfig >/dev/null 2>&1; then
    grub-mkconfig -o /boot/grub/grub.cfg >/dev/null || log "WARNING: grub-mkconfig failed"
  else
    log "WARNING: update-grub not found; regenerate the GRUB config manually"
  fi
}

configure_zswap() {
  local answer="" mem_kb swap_mib avail_kb target_bytes current_bytes
  local zswap_param=/sys/module/zswap/parameters/enabled
  local fstab=/etc/fstab

  mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo || true)"
  [ -n "$mem_kb" ] || { log "WARNING: cannot read MemTotal; skipping zswap"; return 0; }
  swap_mib=$(( (mem_kb * 2 + 1023) / 1024 ))

  if [ "$ASSUME_YES" -ne 1 ]; then
    read -r -p "Configure zswap with a /zswap swap file at 2x RAM (${swap_mib} MiB)? [Y/n] " answer || true
    case "$answer" in
      [nN]|[nN][oO]) log "skipping zswap configuration"; return 0 ;;
    esac
  fi

  if [ ! -e "$zswap_param" ]; then
    log "WARNING: kernel has no zswap support; skipping"
    return 0
  fi

  avail_kb="$(df -Pk / | awk 'NR==2 {print $4}')"
  if [ "${avail_kb:-0}" -lt $((swap_mib * 1024)) ]; then
    log "WARNING: not enough free space on / for /zswap (need ${swap_mib} MiB, have $(( ${avail_kb:-0} / 1024 )) MiB); skipping"
    return 0
  fi

  target_bytes=$((swap_mib * 1024 * 1024))
  if [ -f /zswap ]; then
    current_bytes="$(stat -c %s /zswap)"
    if [ "$current_bytes" -ne "$target_bytes" ]; then
      if swap_active /zswap; then
        log "WARNING: /zswap is active with a different size; leaving it unchanged"
      else
        log "resizing /zswap from $((current_bytes / 1024 / 1024)) MiB to ${swap_mib} MiB"
        rm -f /zswap
      fi
    fi
  fi

  if [ ! -f /zswap ]; then
    log "creating /zswap (${swap_mib} MiB)"
    if ! fallocate -l "${swap_mib}M" /zswap 2>/dev/null; then
      dd if=/dev/zero of=/zswap bs=1M count="$swap_mib" conv=fsync
    fi
  fi

  chmod 600 /zswap

  # Enable zswap before turning the swap file on so no pages bypass it.
  if [ "$(cat "$zswap_param")" != "Y" ]; then
    echo 1 > "$zswap_param" || log "WARNING: could not enable zswap at runtime"
  fi

  if swap_active /zswap; then
    log "/zswap is already active"
  elif mkswap /zswap >/dev/null && swapon /zswap; then
    log "activated /zswap"
  else
    log "WARNING: could not activate /zswap (does / support swap files?)"
  fi

  if ! awk '$1 == "/zswap" {found=1} END {exit !found}' "$fstab" 2>/dev/null; then
    cp -a "$fstab" "${fstab}.bak.$(date +%Y%m%d%H%M%S)" 2>/dev/null || true
    printf '/zswap none swap sw 0 0\n' >> "$fstab"
    log "added /zswap to $fstab"
  fi

  log "zswap enabled (compressor: $(cat /sys/module/zswap/parameters/compressor 2>/dev/null || echo unknown))"

  persist_zswap
}

configure_zswap

# ------------------------------------------------------------ remote access
# The default managed-service port (49374) may already be held by another
# user's OpenCode service, so give this user's service a free port.
free_port() {
  local used port
  used="$(ss -Hltn 2>/dev/null | awk '{print $4}' || true)"
  for port in {49375..49474}; do
    if ! printf '%s\n' "$used" | grep -qE "[:.]${port}$"; then
      printf '%s\n' "$port"
      return 0
    fi
  done
  return 1
}

SERVICE_PORT="$(free_port || true)"
if [ -n "$SERVICE_PORT" ]; then
  as_opencode "$OPENCODE_RUN" service stop >/dev/null 2>&1 || true
  if as_opencode "$OPENCODE_RUN" service set port "$SERVICE_PORT" >/dev/null 2>&1; then
    log "configured OpenCode service port $SERVICE_PORT for $AUTOLOGIN_USER"
  else
    log "WARNING: could not set OpenCode service port to $SERVICE_PORT"
  fi
else
  log "WARNING: could not find a free port; pairing may fail"
fi

log "pairing OpenCode for remote access (opencode pair --remote)"
PAIR_STATUS=0
(
  cd "$AUTOLOGIN_HOME"
  if [ -t 0 ]; then
    as_opencode "$OPENCODE_RUN" pair --remote
  else
    # --yes is required when --remote enables internet exposure non-interactively
    as_opencode "$OPENCODE_RUN" pair --remote --yes
  fi
) || PAIR_STATUS=$?

if [ "$PAIR_STATUS" -ne 0 ]; then
  log "WARNING: 'opencode pair --remote' failed (exit $PAIR_STATUS); re-run it as $AUTOLOGIN_USER"
fi

log "done: reboot to auto-login as $AUTOLOGIN_USER on /dev/$TTY_NAME and start OpenCode"
if [ "$PAIR_STATUS" -eq 0 ]; then
  log "pairing links are one-time; re-run 'opencode pair --remote' as $AUTOLOGIN_USER after reboot if needed"
fi
