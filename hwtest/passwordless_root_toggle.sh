#!/usr/bin/env bash
# passwordless_root_toggle.sh
# Toggles passwordless sudo on/off for the current user.
# Requires root privileges to modify /etc/sudoers.
# Always use visudo to safely edit /etc/sudoers.

set -euo pipefail

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n[WARN] %s\n' "$*" >&2; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

# Check if we're running as root
if [[ "${EUID}" -ne 0 ]]; then
    die "This script must be run as root (e.g. sudo bash $0)"
fi

# Determine the target user (the user who invoked sudo)
if [[ -n "${SUDO_USER:-}" ]]; then
    TARGET_USER="${SUDO_USER}"
else
    # If running directly as root, ask which user to configure
    warn "Running directly as root. Please specify a target user."
    read -r -p "Enter username to configure passwordless sudo: " TARGET_USER
    if [[ -z "${TARGET_USER}" ]]; then
        die "No username provided. Exiting."
    fi
    # Verify the user exists
    if ! id -u "${TARGET_USER}" >/dev/null 2>&1; then
        die "User '${TARGET_USER}' does not exist. Exiting."
    fi
fi

# Check current sudoers configuration for this user
# Look for NOPASSWD entry for the user
CURRENT_STATE="unknown"
if [[ -f /etc/sudoers ]]; then
    # Count NOPASSWD entries for this user
    NOPASSWD_COUNT=$(grep -c "^${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" /etc/sudoers 2>/dev/null || echo "0")
    if [[ "${NOPASSWD_COUNT}" -gt 0 ]]; then
        CURRENT_STATE="passwordless"
    else
        CURRENT_STATE="with password"
    fi
else
    warn "/etc/sudoers not found. Cannot determine current state."
    CURRENT_STATE="unknown"
fi

# Display current state
log "Current sudo state for user '${TARGET_USER}': ${CURRENT_STATE}"

# Ask user which mode they want
log "Which mode would you like to set?"
PS3="Enter your choice (1-3): "
options=(
    "Enable passwordless sudo (NOPASSWD for ${TARGET_USER})"
    "Disable passwordless sudo (require password for ${TARGET_USER})"
    "Show current configuration and exit"
)
select opt in "${options[@]}"; do
    case "${opt}" in
        "Enable passwordless sudo (NOPASSWD for ${TARGET_USER})")
            log "Enabling passwordless sudo for '${TARGET_USER}'..."
            # Backup the sudoers file
            if [[ -f /etc/sudoers ]]; then
                cp /etc/sudoers /etc/sudoers.bak."$(date +%Y%m%d%H%M%S)" || warn "Could not backup /etc/sudoers"
            fi

            # Add NOPASSWD entry using visudo for safety
            ENTRY_FILE="$(mktemp)"
            printf '%s\n' "# Added by passwordless_root_toggle.sh on $(date)" > "${ENTRY_FILE}"
            printf '%s\n' "${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" >> "${ENTRY_FILE}"

            # Use visudo to check and include the file
            if visudo -c -q 2>&1; then
                # visudo is available and valid, use it to add the entry
                mkdir -p /etc/sudoers.d
                cp "${ENTRY_FILE}" /etc/sudoers.d/"${TARGET_USER}"_nopasswd
                chmod 0440 /etc/sudoers.d/"${TARGET_USER}"_nopasswd
                log "✓ Passwordless sudo enabled for '${TARGET_USER}'."
                log "   Entry placed in /etc/sudoers.d/${TARGET_USER}_nopasswd"
                log "   Remember to log out and log back in for changes to take effect."
            else
                warn "visudo check failed. Falling back to direct edit."
                # Fallback: directly append to /etc/sudoers (not recommended)
                if grep -q "^${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" /etc/sudoers 2>/dev/null; then
                    log "✓ Passwordless sudo is already configured for '${TARGET_USER}'."
                else
                    read -r -p "Add '${TARGET_USER} ALL=(ALL) NOPASSWD:ALL' to /etc/sudoers now? This may break sudo if syntax is wrong. Continue? [y/N] " yn
                    case "${yn}" in
                        [Yy]* ) echo "${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers && log "✓ Added NOPASSWD entry to /etc/sudoers. Log out/in to apply." ;;
                        * ) log "Aborted. No changes made." ;;
                    esac
                fi
            fi
            rm -f "${ENTRY_FILE}"
            break
            ;;
        "Disable passwordless sudo (require password for ${TARGET_USER})")
            log "Disabling passwordless sudo for '${TARGET_USER}'..."
            # Remove the NOPASSWD entry
            if [[ -f /etc/sudoers.d/"${TARGET_USER}"_nopasswd ]]; then
                rm -f /etc/sudoers.d/"${TARGET_USER}"_nopasswd
                log "✓ Removed passwordless sudo entry from /etc/sudoers.d/${TARGET_USER}_nopasswd"
                log "   User will now be prompted for their password for sudo operations."
            elif grep -q "^${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" /etc/sudoers 2>/dev/null; then
                # Remove the line from /etc/sudoers
                cp /etc/sudoers /etc/sudoers.bak."$(date +%Y%m%d%H%M%S)"
                sed -i "/^${TARGET_USER} ALL=(ALL) NOPASSWD:ALL/d" /etc/sudoers
                log "✓ Removed NOPASSWD entry from /etc/sudoers."
                log "   User will now be prompted for their password for sudo operations."
            else
                log "No passwordless sudo entry found for '${TARGET_USER}'."
                log "   The user already requires a password for sudo operations."
            fi
            break
            ;;
        "Show current configuration and exit")
            log "Current configuration for '${TARGET_USER}':"
            log "  State: ${CURRENT_STATE}"
            log "  Groups: $(id -Gn "${TARGET_USER}" 2>/dev/null || echo 'unknown')"
            if [[ -f /etc/sudoers.d/"${TARGET_USER}"_nopasswd ]]; then
                log "  Passwordless sudo entry: present in /etc/sudoers.d/${TARGET_USER}_nopasswd"
            elif grep -q "^${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" /etc/sudoers 2>/dev/null; then
                log "  Passwordless sudo entry: present in /etc/sudoers"
            else
                log "  Passwordless sudo entry: not found"
            fi
            log ""
            log "Run this script again to toggle the mode."
            exit 0
            ;;
        *) warn "Invalid choice. Please select 1, 2, or 3." ;;
    esac
done

# Verify the changes
log "Verifying configuration..."
if [[ -f /etc/sudoers.d/"${TARGET_USER}"_nopasswd ]] && [[ -r /etc/sudoers.d/"${TARGET_USER}"_nopasswd ]]; then
    log "✓ Confirmation: Passwordless sudo is enabled for '${TARGET_USER}'."
    log "   File: /etc/sudoers.d/${TARGET_USER}_nopasswd"
    log "   Permissions: $(stat -c '%A' /etc/sudoers.d/${TARGET_USER}_nopasswd)"
elif grep -q "^${TARGET_USER} ALL=(ALL) NOPASSWD:ALL" /etc/sudoers 2>/dev/null; then
    log "✓ Confirmation: Passwordless sudo is enabled for '${TARGET_USER}'."
    log "   Entry found in /etc/sudoers"
else
    log "✓ Confirmation: Passwordless sudo is disabled for '${TARGET_USER}'."
    log "   User will be prompted for password for sudo operations."
fi

log ""
log "Summary:"
log "  User: ${TARGET_USER}"
log "  Mode: $([[ -f /etc/sudoers.d/"${TARGET_USER}"_nopasswd ]] && echo 'passwordless' || echo 'with password')"
log "  Changes take effect after logging out and logging back in (or rebooting)."
log ""
log "IMPORTANT: Test sudo functionality before relying on it:"
log "  sudo ls   # Should work (or prompt for password depending on mode)"
log ""

exit 0