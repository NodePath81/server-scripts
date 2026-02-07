#!/usr/bin/env bash
# =============================================================================
# Server Bootstrap / Initialization Script
# Target:  Debian 13 (trixie) / Ubuntu 24 (noble+)
# Run as:  root, interactively
#
# Idempotent — source of truth is actual system state.
# Supplementary state persisted at /opt/init-script/state/state.json.
# =============================================================================

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# --- Constants ----------------------------------------------------------------

STATE_DIR="/opt/init-script/state"
STATE_FILE="${STATE_DIR}/state.json"
SSH_DROP_IN="/etc/ssh/sshd_config.d/99-init-script.conf"
TARGET_USER=""

# --- Temp directory (cleaned up on exit) --------------------------------------

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

# --- Terminal formatting ------------------------------------------------------

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

info()   { printf '%b[INFO]%b  %s\n' "$GREEN" "$NC" "$*"; }
warn()   { printf '%b[WARN]%b  %s\n' "$YELLOW" "$NC" "$*"; }
error()  { printf '%b[ERROR]%b %s\n' "$RED" "$NC" "$*"; }
fatal()  { error "$*"; exit 1; }
header() { printf '\n%b=== %s ===%b\n\n' "$BOLD" "$*" "$NC"; }

# --- Prompt helpers -----------------------------------------------------------

confirm() {
    local prompt="$1" answer
    while true; do
        read -rp "$prompt [y/n]: " answer
        case "${answer,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     echo "Please answer y or n." ;;
        esac
    done
}

prompt_value() {
    local prompt="$1" value
    read -rp "$prompt: " value
    echo "$value"
}

# Pipefail-safe random string generator from a fixed charset.
random_from_charset() {
    local length="$1" charset="$2"
    local out="" bytes b idx charset_len

    charset_len=${#charset}
    [[ $charset_len -gt 0 ]] || fatal "random_from_charset called with empty charset."

    while (( ${#out} < length )); do
        bytes=$(od -An -N32 -tu1 /dev/urandom)
        for b in $bytes; do
            idx=$(( b % charset_len ))
            out+="${charset:idx:1}"
            (( ${#out} >= length )) && break
        done
    done

    printf '%s' "$out"
}

# --- State management --------------------------------------------------------

init_state() {
    mkdir -p "$STATE_DIR"
    if [[ ! -f "$STATE_FILE" ]]; then
        echo '{}' > "$STATE_FILE"
    fi
}

state_get() {
    jq -r ".[\"$1\"] // empty" "$STATE_FILE"
}

state_set() {
    local tmp
    tmp=$(mktemp -p "$WORK_DIR")
    jq --arg v "$2" ".[\"$1\"] = \$v" "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
}

state_del() {
    local tmp
    tmp=$(mktemp -p "$WORK_DIR")
    jq "del(.[\"$1\"])" "$STATE_FILE" > "$tmp" && mv "$tmp" "$STATE_FILE"
}

# --- Preflight ----------------------------------------------------------------

preflight() {
    [[ $EUID -eq 0 ]] || fatal "This script must be run as root."

    if [[ ! -t 0 ]]; then
        fatal "This script must be run interactively (stdin is not a terminal)."
    fi

    if [[ ! -f /etc/os-release ]]; then
        fatal "Cannot detect OS — /etc/os-release not found."
    fi

    # shellcheck disable=SC1091
    . /etc/os-release

    if [[ "$ID" != "debian" && "$ID" != "ubuntu" ]]; then
        fatal "This script targets Debian or Ubuntu. Detected: $ID"
    fi

    if ! command -v jq &>/dev/null; then
        info "Installing jq (needed for state management)..."
        apt-get update -qq
        apt-get install -y -qq jq
    fi

    init_state
}

# --- Sudo bootstrap ----------------------------------------------------------

ensure_sudo() {
    # Install the sudo package if missing
    if ! dpkg -l sudo 2>/dev/null | grep -q '^ii'; then
        info "sudo is not installed. Installing..."
        apt-get update -qq
        apt-get install -y -qq sudo
    fi

    # Ensure the sudo group exists (the package postinst normally creates it)
    if ! getent group sudo &>/dev/null; then
        groupadd sudo
        info "Created 'sudo' group."
    fi

    # Check whether an uncommented %sudo rule is effective anywhere in sudoers.
    # With icmp-block-inversion OFF analogy: we look for lines whose first
    # non-whitespace token is literally "%sudo".
    if grep -rqE '^[[:space:]]*%sudo[[:space:]]' /etc/sudoers /etc/sudoers.d/ 2>/dev/null; then
        info "%sudo rule is already effective."
        return
    fi

    warn "%sudo rule is not effective. Updating /etc/sudoers..."

    # Back up before modifying — a broken sudoers can lock everyone out
    local sudoers_bak="${WORK_DIR}/sudoers.bak"
    cp -a /etc/sudoers "$sudoers_bak"

    if grep -qE '^[[:space:]]*#[[:space:]]*%sudo[[:space:]]' /etc/sudoers 2>/dev/null; then
        # Uncomment the existing commented-out rule
        sed -i 's/^\([[:space:]]*\)#[[:space:]]*\(%sudo[[:space:]]\)/\1\2/' /etc/sudoers
        info "Uncommented existing %sudo rule in /etc/sudoers."
    else
        # No %sudo line at all — append the standard rule
        printf '\n# Added by init-script\n%%sudo\tALL=(ALL:ALL) ALL\n' >> /etc/sudoers
        info "Appended %sudo rule to /etc/sudoers."
    fi

    # Validate — rollback immediately on failure
    if ! visudo -c -q 2>/dev/null; then
        warn "sudoers syntax check failed after modification. Restoring backup..."
        cp -a "$sudoers_bak" /etc/sudoers
        fatal "Could not make %sudo rule effective. /etc/sudoers restored. Inspect manually."
    fi
    info "sudoers syntax validated (visudo -c)."
}

# =============================================================================
# Section 1 — User management
# =============================================================================

section_user() {
    header "Step 1: User Management"

    ensure_sudo

    if confirm "Have you already created a sudo-capable user?"; then
        TARGET_USER=$(prompt_value "Enter the username")

        if ! id "$TARGET_USER" &>/dev/null; then
            fatal "User '$TARGET_USER' does not exist."
        fi

        if ! sudo -l -U "$TARGET_USER" &>/dev/null; then
            fatal "User '$TARGET_USER' does not have effective sudo privileges (checked via 'sudo -l -U')."
        fi

        info "Verified: '$TARGET_USER' exists and has effective sudo privileges."
        return
    fi

    # No existing user — check state for a previously created one
    local recorded_user
    recorded_user=$(state_get created_user)

    if [[ -n "$recorded_user" ]]; then
        info "State records a previously created user: '$recorded_user'"

        if id "$recorded_user" &>/dev/null; then
            if confirm "Delete user '$recorded_user' and recreate?"; then
                local del_flag=""
                if confirm "Also delete the user's home directory?"; then
                    del_flag="--remove"
                fi

                warn "Killing any processes owned by '$recorded_user'..."
                pkill -u "$recorded_user" 2>/dev/null || true
                sleep 1

                if ! userdel $del_flag "$recorded_user"; then
                    fatal "Failed to delete user '$recorded_user'. Resolve manually before re-running."
                fi
                state_del created_user
                info "User '$recorded_user' deleted."
            else
                info "Keeping existing user '$recorded_user'."
                TARGET_USER="$recorded_user"
                return
            fi
        else
            warn "User '$recorded_user' is in state but does not exist on the system. Clearing stale state."
            state_del created_user
        fi
    fi

    # --- Create a new user ----------------------------------------------------

    # Random username: first char letter, rest alphanumeric, total 8
    local username
    username="$(random_from_charset 1 'abcdefghijklmnopqrstuvwxyz')$(random_from_charset 7 'abcdefghijklmnopqrstuvwxyz0123456789')"
    # Guard against (astronomically unlikely) collision
    while id "$username" &>/dev/null; do
        username="$(random_from_charset 1 'abcdefghijklmnopqrstuvwxyz')$(random_from_charset 7 'abcdefghijklmnopqrstuvwxyz0123456789')"
    done

    # Random password: 12 chars from upper/lower/digits/punctuation
    # Charset is explicitly restricted for deterministic, portable generation.
    local password
    password=$(random_from_charset 12 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!@#$%^&*_+=-')

    useradd -m -s /bin/bash -G sudo "$username"

    # Set password via chpasswd stdin — never visible in process args or logs.
    # printf is a bash builtin, so no external process is spawned.
    if ! printf '%s:%s\n' "$username" "$password" | chpasswd; then
        fatal "Failed to set password for '$username'."
    fi

    state_set created_user "$username"

    info "User created successfully."
    # Credentials are printed exclusively to /dev/tty so they cannot leak
    # into logs or redirected stdout.
    {
        echo ""
        printf '  %bUsername:%b %b%s%b\n' "$BOLD" "$NC" "$GREEN" "$username" "$NC"
        printf '  %bPassword:%b %b%s%b\n' "$BOLD" "$NC" "$GREEN" "$password" "$NC"
        echo ""
    } > /dev/tty
    warn "Record these credentials NOW. The password is not stored anywhere."
    warn "Clear your terminal scrollback after recording."
    echo ""

    TARGET_USER="$username"
}

# =============================================================================
# Section 2 — Hostname
# =============================================================================

section_hostname() {
    header "Step 2: Hostname Configuration"

    if ! confirm "Update the hostname?"; then
        info "Skipping hostname configuration."
        return
    fi

    local hostname
    while true; do
        hostname=$(prompt_value "Enter the desired hostname (FQDN not required)")

        if [[ -z "$hostname" ]]; then
            error "Hostname cannot be empty."
            continue
        fi

        if (( ${#hostname} > 253 )); then
            error "Hostname exceeds 253 characters."
            continue
        fi

        if ! [[ "$hostname" =~ ^[a-zA-Z0-9.-]+$ ]]; then
            error "Invalid characters. Only [a-zA-Z0-9.-] allowed."
            continue
        fi

        local valid=true
        IFS='.' read -ra labels <<< "$hostname"
        for label in "${labels[@]}"; do
            if [[ -z "$label" ]]; then
                error "Empty label (consecutive dots)."
                valid=false; break
            fi
            if (( ${#label} > 63 )); then
                error "Label '$label' exceeds 63 characters."
                valid=false; break
            fi
            if [[ "$label" =~ ^- || "$label" =~ -$ ]]; then
                error "Label '$label' must not start or end with '-'."
                valid=false; break
            fi
        done
        $valid && break
    done

    local current_hostname
    current_hostname=$(hostnamectl hostname 2>/dev/null || hostname)

    if [[ "$current_hostname" == "$hostname" ]]; then
        info "Hostname is already '$hostname'. No change needed."
    else
        hostnamectl set-hostname "$hostname"
        info "Hostname changed: '$current_hostname' → '$hostname'."
    fi
}

# =============================================================================
# Section 3 — Package installation
# =============================================================================

section_packages() {
    header "Step 3: Package Installation (podman, firewalld, tailscale)"

    # --- Distribution packages ------------------------------------------------
    local pkgs=()

    for pkg in podman firewalld; do
        if dpkg -l "$pkg" 2>/dev/null | grep -q '^ii'; then
            info "$pkg is already installed."
        else
            pkgs+=("$pkg")
        fi
    done

    if [[ ${#pkgs[@]} -gt 0 ]]; then
        info "Installing from distro repos: ${pkgs[*]}"
        apt-get update -qq
        apt-get install -y "${pkgs[@]}"
    fi

    # --- Tailscale (official repo) --------------------------------------------
    # Ensure official repo is present regardless of whether tailscale is installed
    _ensure_tailscale_repo() {
        # shellcheck disable=SC1091
        . /etc/os-release
        local distro_id="$ID"
        local codename="${VERSION_CODENAME:?VERSION_CODENAME not set in /etc/os-release}"

        apt-get install -y -qq curl gnupg

        curl -fsSL "https://pkgs.tailscale.com/stable/${distro_id}/${codename}.noarmor.gpg" \
            | tee /usr/share/keyrings/tailscale-archive-keyring.gpg >/dev/null

        curl -fsSL "https://pkgs.tailscale.com/stable/${distro_id}/${codename}.tailscale-keyring.list" \
            | tee /etc/apt/sources.list.d/tailscale.list >/dev/null

        apt-get update -qq
    }

    if command -v tailscale &>/dev/null; then
        info "tailscale is already installed."
        # Enforce official repo origin — warn-only is insufficient per requirements
        if ! apt-cache policy tailscale 2>/dev/null | grep -q 'pkgs.tailscale.com'; then
            warn "tailscale is NOT installed from the official Tailscale repository."
            warn "Adding official repo and reinstalling tailscale from pkgs.tailscale.com..."
            _ensure_tailscale_repo
            apt-get install -y --allow-downgrades tailscale
            info "tailscale reinstalled from official repository."
        fi
    else
        info "Adding official Tailscale repository..."
        _ensure_tailscale_repo
        apt-get install -y tailscale
        info "Tailscale installed."
    fi

    systemctl enable --now tailscaled
    info "tailscaled service enabled and running."
}

# =============================================================================
# Section 4 — SSH authorized keys
# =============================================================================

section_ssh_keys() {
    header "Step 4: SSH Authorized Keys"

    local user_home ssh_dir auth_keys
    user_home=$(getent passwd "$TARGET_USER" | cut -d: -f6)
    ssh_dir="${user_home}/.ssh"
    auth_keys="${ssh_dir}/authorized_keys"

    local needs_keys=false

    if [[ ! -f "$auth_keys" ]] || [[ ! -s "$auth_keys" ]]; then
        warn "No SSH authorized_keys found for user '$TARGET_USER'."
        needs_keys=true
    else
        info "Current authorized_keys for '$TARGET_USER':"
        echo "---"
        cat "$auth_keys"
        echo "---"
        if confirm "Replace SSH authorized_keys with a new set?"; then
            needs_keys=true
        else
            info "Keeping existing SSH keys."
            return
        fi
    fi

    if $needs_keys; then
        _write_ssh_keys "$ssh_dir" "$auth_keys"
    fi
}

_write_ssh_keys() {
    local ssh_dir="$1" auth_keys="$2"

    echo ""
    info "Enter public key(s), one per line."
    info "Press Ctrl-D on a new line when done:"
    echo ""

    # Ensure .ssh dir exists first so the temp file is on the same filesystem,
    # guaranteeing an atomic rename(2) when we mv it into place.
    mkdir -p "$ssh_dir"
    chmod 700 "$ssh_dir"
    chown "${TARGET_USER}:${TARGET_USER}" "$ssh_dir"

    local tmp_keys line_count=0
    tmp_keys=$(mktemp "${ssh_dir}/.authorized_keys.tmp.XXXXXX")

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        echo "$line" >> "$tmp_keys"
        line_count=$((line_count + 1))
    done

    if [[ $line_count -eq 0 ]]; then
        rm -f "$tmp_keys"
        fatal "No keys provided. At least one SSH public key is required."
    fi

    chmod 600 "$tmp_keys"
    chown "${TARGET_USER}:${TARGET_USER}" "$tmp_keys"

    # Atomic rename — same filesystem guaranteed
    mv "$tmp_keys" "$auth_keys"

    echo ""
    info "$line_count key(s) written to $auth_keys"
}

# =============================================================================
# Section 5 — Tailscale configuration
# =============================================================================

section_tailscale() {
    header "Step 5: Tailscale Configuration"

    if ! confirm "Configure/update tailscale?"; then
        info "Skipping tailscale configuration."
        return
    fi

    info "Running 'tailscale up'. You will be prompted to authenticate if needed."
    warn "This may block until you complete browser-based login."
    echo ""

    tailscale up --accept-dns=false --accept-routes=false

    echo ""
    info "Tailscale configured (accept-dns=false, accept-routes=false)."
    tailscale status
}

# =============================================================================
# Section 6 — Connectivity verification
# =============================================================================

section_verify_connectivity() {
    header "Step 6: Connectivity Verification"

    while true; do
        echo ""
        warn "Before continuing, open a SEPARATE terminal and verify you can:"
        echo "  1. Reach this machine over Tailscale (by Tailscale IP or MagicDNS name)"
        echo "  2. SSH in as '$TARGET_USER' using your public key"
        echo ""
        warn "The next steps will DISABLE root login and password-based SSH."
        warn "If you cannot log in via tailscale + SSH key, you risk being locked out."
        echo ""

        if confirm "Can you successfully log in via tailscale + SSH key?"; then
            info "Connectivity verified by operator. Proceeding."
            break
        fi

        echo ""
        warn "Returning to SSH key / tailscale configuration."

        if confirm "Reconfigure SSH authorized_keys?"; then
            section_ssh_keys
        fi

        if confirm "Reconfigure tailscale?"; then
            section_tailscale
        fi
    done
}

# =============================================================================
# Section 7 — SSH hardening
# =============================================================================

section_ssh_hardening() {
    header "Step 7: SSH Hardening"

    # Check current effective config via sshd -T (authoritative)
    local eff_root eff_pw eff_kbd
    eff_root=$(sshd -T 2>/dev/null | grep -i '^permitrootlogin '  | awk '{print tolower($2)}')
    eff_pw=$(sshd -T 2>/dev/null   | grep -i '^passwordauthentication ' | awk '{print tolower($2)}')
    eff_kbd=$(sshd -T 2>/dev/null  | grep -i '^kbdinteractiveauthentication ' | awk '{print tolower($2)}')

    if [[ "$eff_root" == "no" && "$eff_pw" == "no" && "$eff_kbd" == "no" ]]; then
        info "SSH is already hardened:"
        echo "  PermitRootLogin              = $eff_root"
        echo "  PasswordAuthentication       = $eff_pw"
        echo "  KbdInteractiveAuthentication = $eff_kbd"
        return
    fi

    info "Writing SSH hardening config to $SSH_DROP_IN"

    mkdir -p /etc/ssh/sshd_config.d

    # Back up existing drop-in so we can rollback on validation failure
    local dropin_existed=false
    if [[ -f "$SSH_DROP_IN" ]]; then
        cp -a "$SSH_DROP_IN" "${WORK_DIR}/99-init-script.conf.bak"
        dropin_existed=true
    fi

    cat > "$SSH_DROP_IN" <<'SSHEOF'
# Managed by init-script — do not edit manually.
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
SSHEOF

    # Validate before reloading — rollback on failure
    if ! sshd -t; then
        warn "sshd -t failed. Rolling back $SSH_DROP_IN..."
        if $dropin_existed; then
            cp -a "${WORK_DIR}/99-init-script.conf.bak" "$SSH_DROP_IN"
        else
            rm -f "$SSH_DROP_IN"
        fi
        fatal "sshd configuration test failed after writing hardening config. Drop-in rolled back. Inspect other sshd config files."
    fi
    info "sshd -t passed."

    # Reload (not restart — preserves existing connections)
    systemctl reload sshd 2>/dev/null || systemctl reload ssh
    info "SSH service reloaded."

    # Verify effective config
    local v_root v_pw v_kbd
    v_root=$(sshd -T | grep -i '^permitrootlogin '  | awk '{print tolower($2)}')
    v_pw=$(sshd -T   | grep -i '^passwordauthentication ' | awk '{print tolower($2)}')
    v_kbd=$(sshd -T  | grep -i '^kbdinteractiveauthentication ' | awk '{print tolower($2)}')

    info "Effective SSH config after reload:"
    echo "  PermitRootLogin              = $v_root"
    echo "  PasswordAuthentication       = $v_pw"
    echo "  KbdInteractiveAuthentication = $v_kbd"

    if [[ "$v_root" != "no" || "$v_pw" != "no" || "$v_kbd" != "no" ]]; then
        warn "One or more settings did not take effect. Another config file may be overriding $SSH_DROP_IN."
        warn "Inspect with: sshd -T | grep -iE 'permitrootlogin|passwordauthentication|kbdinteractiveauthentication'"
    fi
}

# =============================================================================
# Section 8 — Firewall configuration
# =============================================================================

section_firewall() {
    header "Step 8: Firewall Configuration"

    # --- 8a. Disable ufw if present ------------------------------------------
    if command -v ufw &>/dev/null; then
        if ufw status 2>/dev/null | grep -qi 'active'; then
            warn "Disabling ufw..."
            ufw disable
        fi
        systemctl disable ufw 2>/dev/null || true
        info "ufw disabled."
    else
        info "ufw is not installed (nothing to disable)."
    fi

    # --- 8b. Enable firewalld -------------------------------------------------
    systemctl enable --now firewalld
    info "firewalld enabled and running."

    # --- 8c. Check nft backend ------------------------------------------------
    if grep -qiE '^\s*FirewallBackend\s*=\s*nftables' /etc/firewalld/firewalld.conf 2>/dev/null; then
        info "firewalld backend: nftables."
    else
        warn "firewalld is NOT using the nftables backend."
        warn "Edit /etc/firewalld/firewalld.conf → FirewallBackend=nftables, then restart firewalld."
    fi

    # --- 8d. Configure public zone (permanent) --------------------------------
    info "Configuring public zone permanent rules..."
    warn "This removes ALL existing permanent services and ports from the public zone,"
    warn "then adds only 443/tcp, 443/udp, and ICMP ping."

    # Remove all existing services
    local svc
    for svc in $(firewall-cmd --permanent --zone=public --list-services 2>/dev/null); do
        firewall-cmd --permanent --zone=public --remove-service="$svc" >/dev/null
        info "  removed service: $svc"
    done

    # Remove all existing port rules
    local port
    for port in $(firewall-cmd --permanent --zone=public --list-ports 2>/dev/null); do
        firewall-cmd --permanent --zone=public --remove-port="$port" >/dev/null
        info "  removed port: $port"
    done

    # Add 443/tcp and 443/udp
    firewall-cmd --permanent --zone=public --add-port=443/tcp >/dev/null
    firewall-cmd --permanent --zone=public --add-port=443/udp >/dev/null
    info "Permanently allowed: 443/tcp, 443/udp."

    # Allow ICMP ping: ensure echo-request is not blocked
    # With icmp-block-inversion OFF (default), unblocked ICMP types are allowed.
    firewall-cmd --permanent --zone=public --remove-icmp-block=echo-request 2>/dev/null || true
    firewall-cmd --permanent --zone=public --remove-icmp-block-inversion 2>/dev/null || true
    info "ICMP echo-request (ping) allowed."

    # --- 8e. Trust tailscale0 -------------------------------------------------
    # --change-interface handles the case where tailscale0 is already in another zone.
    # Works even if the interface does not exist yet; the assignment is applied when it appears.
    firewall-cmd --permanent --zone=trusted --change-interface=tailscale0 >/dev/null
    info "Interface tailscale0 assigned to trusted zone (all traffic trusted)."

    # --- 8f. Reload to apply permanent rules ----------------------------------
    firewall-cmd --reload
    info "firewalld reloaded (permanent rules applied)."

    # --- 8g. Temporary port 22 (runtime only, NOT permanent) ------------------
    firewall-cmd --zone=public --add-port=22/tcp >/dev/null
    warn "Port 22/tcp temporarily allowed (runtime only — lost on firewalld reload/restart)."
    warn "Revoke when ready:  firewall-cmd --zone=public --remove-port=22/tcp"

    # --- 8h. Show final state -------------------------------------------------
    echo ""
    info "Public zone:"
    firewall-cmd --zone=public --list-all
    echo ""
    info "Trusted zone:"
    firewall-cmd --zone=trusted --list-all
}

# =============================================================================
# Main
# =============================================================================

main() {
    echo ""
    printf '%bServer Bootstrap / Initialization Script%b\n' "$BOLD" "$NC"
    printf 'Target: Debian 13 / Ubuntu 24  •  Run as root, interactively\n'
    echo ""

    preflight

    section_user
    section_hostname
    section_packages
    section_ssh_keys
    section_tailscale
    section_verify_connectivity
    section_ssh_hardening
    section_firewall

    header "Done"
    info "Server initialization complete."
    info "State file: $STATE_FILE"
    echo ""
    warn "Port 22/tcp is temporarily open. Revoke when you no longer need direct SSH:"
    echo "  firewall-cmd --zone=public --remove-port=22/tcp"
    echo ""
}

main "$@"
