#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
. "$script_dir/lib/log.sh"

log "==> Checking if rclone is installed..."
if ! command -v rclone &>/dev/null; then
    log "Error: rclone is not installed. Please install it first (e.g., ./install-rclone.sh)."
    exit 1
fi

# Fixed name, not auto-detected by backend type: a personal Nextcloud remote
# (setup-personal-nextcloud.sh) is also type 'webdav', so picking by type would
# be ambiguous once both exist. This remote is what docker bind-mounts into
# the agent container, so the name must stay exactly 'agents-nextcloud'.
REMOTE_NAME="agents-nextcloud"

log "==> Checking for existing rclone remote '${REMOTE_NAME}'..."
if ! rclone listremotes 2>/dev/null | grep -qx "${REMOTE_NAME}:"; then
    echo ""
    echo "No '${REMOTE_NAME}' remote found. Let's set it up."
    echo "(If you have 2FA enabled, create an app password first under"
    echo "Nextcloud Settings > Security, and paste that in below instead"
    echo "of your login password.)"
    echo ""
    read -rp "Nextcloud URL (e.g. https://cloud.example.com): " nc_url
    nc_url="${nc_url%/}"
    read -rp "Nextcloud WebDAV user ID (the UID in the WebDAV URL; may differ from your login/email): " nc_uid
    read -rp "Nextcloud login username (may be an email): " nc_user
    read -rsp "Nextcloud password (or app password): " nc_password
    echo ""

    log "==> Creating rclone remote '${REMOTE_NAME}'..."
    rclone config create "${REMOTE_NAME}" webdav \
        url "${nc_url}/remote.php/dav/files/${nc_uid}/" \
        vendor nextcloud \
        user "${nc_user}" \
        pass "${nc_password}" \
        --obscure 2>&1 | tee -a "$LOG_FILE"
    unset nc_password
fi
log "==> Using remote: ${REMOTE_NAME}"

get_remote_url() {
    rclone config show "$REMOTE_NAME" 2>/dev/null \
        | awk '/^url[[:space:]]*=/ { sub(/^[^=]*=[[:space:]]*/, ""); print; exit }'
}

is_nextcloud_dav_url() {
    local candidate="$1" uid
    [[ "$candidate" == https://* || "$candidate" == http://* ]] || return 1
    [[ "$candidate" == */remote.php/dav/files/* ]] || return 1
    uid="${candidate#*/remote.php/dav/files/}"
    uid="${uid%/}"
    [[ -n "$uid" && "$uid" != */* && "$uid" != *'?'* && "$uid" != *'#'* ]]
}

probe_remote() {
    local remote_listing entry_count
    if remote_listing="$(rclone lsf --max-depth 1 "${REMOTE_NAME}:" 2>&1)"; then
        entry_count="$(printf '%s\n' "$remote_listing" | awk 'NF { n++ } END { print n+0 }')"
        log "    WebDAV root is reachable (${entry_count} immediate entries)."
        return 0
    fi
    log "    WebDAV root check failed: ${remote_listing}"
    return 1
}

repair_remote_url() {
    local old_url="$1" suggested_base="$2" entered_base nc_uid new_url
    echo ""
    echo "Enter the Nextcloud base URL and WebDAV UID."
    echo "Use the URL's user ID from Nextcloud Settings > WebDAV; it may differ from the login/email."
    if [[ -n "$suggested_base" ]]; then
        read -rp "Nextcloud base URL [${suggested_base}]: " entered_base
        entered_base="${entered_base:-$suggested_base}"
    else
        read -rp "Nextcloud base URL (e.g. https://cloud.example.com): " entered_base
    fi
    entered_base="${entered_base%/}"
    read -rp "Nextcloud WebDAV UID: " nc_uid

    if [[ -z "$entered_base" || -z "$nc_uid" ]]; then
        log "Error: base URL and WebDAV UID are both required. The mount/service was not changed."
        return 1
    fi
    if [[ "$entered_base" != https://* && "$entered_base" != http://* ]] || [[ "$entered_base" == */remote.php/* ]]; then
        log "Error: enter only the Nextcloud base URL (scheme and host, plus any install subdirectory)."
        log "The mount/service was not changed."
        return 1
    fi
    if [[ "$nc_uid" == */* || "$nc_uid" == *'?'* || "$nc_uid" == *'#'* ]]; then
        log "Error: the WebDAV UID cannot contain URL path separators, '?' or '#'."
        log "The mount/service was not changed."
        return 1
    fi

    new_url="${entered_base}/remote.php/dav/files/${nc_uid}/"
    log "==> Updating only the WebDAV URL for ${REMOTE_NAME}; saved login credentials are unchanged."
    if update_error="$(rclone config update "$REMOTE_NAME" url "$new_url" 2>&1 >/dev/null)"; then
        :
    else
        log "Error: rclone could not update the remote URL. The mount/service was not changed."
        log "rclone details: ${update_error}"
        return 1
    fi

    if probe_remote; then
        log "    WebDAV URL verified."
        return 0
    fi

    log "Error: the new URL still cannot list the WebDAV root. Restoring the previous URL."
    if [[ -n "$old_url" ]]; then
        if restore_error="$(rclone config update "$REMOTE_NAME" url "$old_url" 2>&1 >/dev/null)"; then
            log "    Previous URL restored. The mount/service was not changed."
        else
            log "    WARNING: restoring the previous URL failed: ${restore_error}"
        fi
    fi
    return 1
}

# Validate both the standard Nextcloud DAV URL shape and the live remote root
# before touching the mount or service. Existing remotes keep their saved login
# credentials; a correction asks only for the base URL and WebDAV UID.
log "==> Validating the Nextcloud WebDAV URL before changing the mount..."
current_url="$(get_remote_url)" || current_url=""
if ! is_nextcloud_dav_url "$current_url"; then
    log "    Configured URL is not in the standard /remote.php/dav/files/<UID>/ form."
    suggested_base="${current_url%%/remote.php/*}"
    [[ "$suggested_base" != "$current_url" ]] || suggested_base=""
    repair_remote_url "$current_url" "$suggested_base" || exit 1
elif ! probe_remote; then
    log "    The saved URL may contain the wrong WebDAV UID, or the server/login may be unreachable."
    suggested_base="${current_url%%/remote.php/*}"
    repair_remote_url "$current_url" "$suggested_base" || exit 1
fi

MOUNT_DIR="${HOME}/rclone/${REMOTE_NAME}"
# Must match the container user (node=1000) so the docker bind-mount of this
# FUSE mount is readable inside the container.
MOUNT_UID=1000
MOUNT_GID=1000
SERVICE_DIR="${HOME}/.config/systemd/user"
SERVICE_NAME="agents-nextcloud-mount.service"
SERVICE_FILE="${SERVICE_DIR}/${SERVICE_NAME}"

log "==> Creating mount directory at ${MOUNT_DIR}..."
mkdir -p "${MOUNT_DIR}"

log "==> Creating systemd user service directory..."
mkdir -p "${SERVICE_DIR}"

log "==> Unmounting existing mount if present..."
fusermount3 -u "${MOUNT_DIR}" 2>/dev/null || fusermount -u "${MOUNT_DIR}" 2>/dev/null || true

# fuse user_allow_other: dockerd reads this FUSE mount as root to bind-mount it
# into the agent container, and FUSE blocks even root by default. allow_root
# would be the minimal-exposure option, but rclone's mount has dropped support
# for it upstream (bazil/fuse#144) — it's silently ignored — so allow_other is
# the only flag that actually works, despite opening the mount to all host users.
if ! grep -qE '^\s*user_allow_other' /etc/fuse.conf 2>/dev/null; then
    log "==> /etc/fuse.conf missing user_allow_other (required for docker to read this mount). Adding (may prompt for sudo password)..."
    if echo 'user_allow_other' | sudo tee -a /etc/fuse.conf >/dev/null; then
        log "    Added."
    else
        log "    [action needed] run once: echo user_allow_other | sudo tee -a /etc/fuse.conf"
    fi
fi

log "==> Creating systemd service file at ${SERVICE_FILE}..."
cat << EOF > "${SERVICE_FILE}"
[Unit]
Description=RClone Agent Nextcloud Mount Service
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
ExecStart=/usr/bin/rclone mount ${REMOTE_NAME}: %h/rclone/${REMOTE_NAME} \\
  --config=%h/.config/rclone/rclone.conf \\
  --allow-other --uid ${MOUNT_UID} --gid ${MOUNT_GID} --umask 0022 \\
  --vfs-cache-mode writes \\
  --dir-cache-time 10s
ExecStop=/bin/fusermount3 -u %h/rclone/${REMOTE_NAME}
Restart=on-failure
RestartSec=10

[Install]
WantedBy=default.target
EOF

log "==> Enabling linger so the mount starts at boot (no desktop login needed)..."
if loginctl show-user "$USER" 2>/dev/null | grep -q "Linger=yes"; then
    log "    Linger already enabled for ${USER}."
elif sudo loginctl enable-linger "$USER"; then
    log "    Linger enabled for ${USER}."
else
    log "    [action needed] run once to mount on boot without login:"
    log "        sudo loginctl enable-linger $USER"
fi

log "==> Reloading systemd user daemon..."
systemctl --user daemon-reload

log "==> Enabling and starting ${SERVICE_NAME}..."
systemctl --user enable "${SERVICE_NAME}"
systemctl --user restart "${SERVICE_NAME}" # restart: apply the new unit when re-run

log "==> Capturing diagnostics snapshot for debugging..."
{
    echo "---- systemctl status ----"
    systemctl --user status "${SERVICE_NAME}" --no-pager || true
    echo "---- journalctl (last 30 lines) ----"
    journalctl --user -u "${SERVICE_NAME}" -n 30 --no-pager -l || true
    echo "---- /etc/fuse.conf ----"
    grep -E 'allow_other' /etc/fuse.conf 2>/dev/null || echo "(user_allow_other not found)"
    echo "---- mount check ----"
    mountpoint "${MOUNT_DIR}" 2>&1 || true
    echo "---- dir listing (first 20) ----"
    ls -la "${MOUNT_DIR}" 2>&1 | head -20 || true
} 2>&1 | tee -a "$LOG_FILE"

log ""
log "==> Setup complete! Agent Nextcloud mounted at ${MOUNT_DIR}"
log "==> Full run log + diagnostics saved to: ${LOG_FILE}"
log "==> If something looks wrong, just paste the contents of that file."
