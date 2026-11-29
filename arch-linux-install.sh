#!/usr/bin/env bash
set -euo pipefail

REPO_URL="${ARCH_INSTALL_REPO_URL:-https://github.com/KakiGit/dotfiles}"
REPO_REF="${ARCH_INSTALL_REPO_REF:-master}"
WORKDIR="${ARCH_INSTALL_DIR:-/root/arch-install}"
IDENTITY="${ARCH_INSTALL_IDENTITY:-$WORKDIR/identity.yml}"
CREDS="$WORKDIR/credentials.env"
WIFI="$WORKDIR/wifi.env"
SSH_KEYS="$WORKDIR/ssh_keys.txt"
NM_WIFI="/etc/NetworkManager/system-connections/wifi.nmconnection"
SECRETS=""
REPO_DIR=""

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

cleanup() {
    [[ -n "$SECRETS" ]] && shred -u "$SECRETS" 2>/dev/null || true
}
trap cleanup EXIT

[[ $EUID -eq 0 ]] || die "run as root inside arch-chroot"
command -v pacman >/dev/null || die "this must run on Arch Linux"

locate_repo() {
    local self_dir=""
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    fi
    if [[ -n "$self_dir" && -d "$self_dir/ansible" ]]; then
        REPO_DIR="$self_dir"
        return
    fi
    REPO_DIR="$WORKDIR/repo"
    [[ -d "$REPO_DIR/ansible" ]] && return
    mkdir -p "$WORKDIR"
    log "downloading installer payload"
    curl -fsSL "$REPO_URL/archive/refs/heads/$REPO_REF.tar.gz" | tar -xz -C "$WORKDIR"
    rm -rf "$REPO_DIR"
    mv "$WORKDIR/dotfiles-$REPO_REF" "$REPO_DIR"
}

identity_get() {
    sed -n "s/^$1:[[:space:]]*//p" "$IDENTITY" | head -n1 | sed -E 's/^"(.*)"$/\1/'
}

create_templates() {
    [[ -f "$IDENTITY" ]] && return 0
    mkdir -p "$WORKDIR"
    local src dst host
    cp "$REPO_DIR/identity.example.yml" "$IDENTITY"
    host="$(cat /etc/hostname 2>/dev/null || true)"
    [[ -n "$host" ]] && sed -i "s/^hostname:.*/hostname: \"$host\"/" "$IDENTITY"
    for src in credentials.env.example wifi.env.example ssh_keys.example.txt; do
        case "$src" in
            credentials.env.example) dst="$CREDS" ;;
            wifi.env.example) dst="$WIFI" ;;
            ssh_keys.example.txt) dst="$SSH_KEYS" ;;
        esac
        cp "$REPO_DIR/$src" "$dst"
    done
    chmod 600 "$IDENTITY" "$CREDS" "$WIFI" "$SSH_KEYS"
    printf '\nTemplates created:\n  %s\n  %s\n  %s\n  %s\n\nFill them, plug in an enrolled YubiKey, then rerun this script.\n' \
        "$IDENTITY" "$CREDS" "$WIFI" "$SSH_KEYS"
    exit 0
}

validate_identity() {
    local key
    for key in hostname user timezone locale keymap profile features login_shell; do
        [[ -n "$(identity_get "$key")" ]] || die "identity.yml: missing $key"
    done
    TARGET_HOST="$(identity_get hostname)"
    TARGET_USER="$(identity_get user)"
    FEATURES="$(identity_get features)"
    ENROLL_HOST="$(identity_get enroll_host)"
    WIFI_FILE="$(identity_get wifi_file)"
    [[ "$TARGET_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "identity.yml: invalid user"
    ENROLL_HOST="${ENROLL_HOST:-true}"
    WIFI_FILE="${WIFI_FILE:-wifi.env}"
}

install_ansible() {
    log "installing Ansible"
    pacman -Syu --noconfirm
    pacman -S --needed --noconfirm ansible pyalpm expac python
}

load_secrets() {
    local line_file="$WIFI" lines=()
    USER_PASSWORD=""
    ROOT_PASSWORD=""
    WIFI_SSID=""
    WIFI_PASSWORD=""

    if [[ -f "$CREDS" ]]; then
        set -a
        # shellcheck disable=SC1090
        . "$CREDS"
        set +a
    fi

    if [[ -z "${USER_PASSWORD:-}" ]]; then
        if getent passwd "$TARGET_USER" >/dev/null 2>&1; then
            USER_PASSWORD=""
        else
            [[ -r /dev/tty ]] || die "no TTY to prompt for $TARGET_USER password"
            read -r -s -p "Password for $TARGET_USER: " USER_PASSWORD < /dev/tty
            printf '\n'
        fi
    fi

    if [[ -f "$NM_WIFI" ]]; then
        WIFI_SSID="existing"
        WIFI_PASSWORD="existing"
        return
    fi

    [[ "$WIFI_FILE" = /* ]] && line_file="$WIFI_FILE" || line_file="$(dirname "$IDENTITY")/$WIFI_FILE"
    if [[ -f "$line_file" ]]; then
        mapfile -t lines < "$line_file"
        if [[ ${#lines[@]} -eq 2 && "${lines[0]}" == SSID=* && "${lines[1]}" == PASSWORD=* ]]; then
            WIFI_SSID="${lines[0]#SSID=}"
            WIFI_PASSWORD="${lines[1]#PASSWORD=}"
        fi
    fi

    [[ -r /dev/tty ]] || die "Wi-Fi credentials required; no TTY"
    [[ -n "$WIFI_SSID" ]] || read -r -p "Wi-Fi SSID: " WIFI_SSID < /dev/tty
    if [[ -z "$WIFI_PASSWORD" ]]; then
        read -r -s -p "Wi-Fi password: " WIFI_PASSWORD < /dev/tty
        printf '\n'
    fi
    [[ -n "$WIFI_SSID" && -n "$WIFI_PASSWORD" ]] || die "empty Wi-Fi credentials"
}

write_secrets() {
    SECRETS="$(mktemp /dev/shm/arch-install-secrets.XXXXXX.json)"
    USER_PASSWORD="$USER_PASSWORD" ROOT_PASSWORD="$ROOT_PASSWORD" \
    WIFI_SSID="$WIFI_SSID" WIFI_PASSWORD="$WIFI_PASSWORD" \
    python3 - "$SECRETS" <<'PY'
import json, os, sys
json.dump({
    "user_password": os.environ["USER_PASSWORD"],
    "root_password": os.environ["ROOT_PASSWORD"],
    "wifi_ssid": os.environ["WIFI_SSID"],
    "wifi_password": os.environ["WIFI_PASSWORD"],
}, open(sys.argv[1], "w"))
PY
}

in_chroot() {
    command -v systemd-detect-virt >/dev/null &&
        systemd-detect-virt --chroot >/dev/null 2>&1
}

run_as_user() {
    runuser -u "$TARGET_USER" -- env \
        HOME="/home/$TARGET_USER" \
        DOTFILES_DIR="/home/$TARGET_USER/dotfiles" \
        DOTFILES_HOST="$TARGET_HOST" \
        FEATURES="$FEATURES" "$@"
}

enroll_host() {
    [[ "$ENROLL_HOST" == "true" ]] || return 0
    command -v pcscd >/dev/null || die "pcscd is not installed"
    command -v age-plugin-yubikey >/dev/null || die "age-plugin-yubikey is not installed"

    local pid="" keys
    mkdir -p /run/pcscd
    if [[ ! -S /run/pcscd/pcscd.comm ]]; then
        log "starting pcscd for YubiKey enrollment"
        pcscd -f --disable-polkit >/var/log/pcscd-install.log 2>&1 &
        pid=$!
        for _ in {1..20}; do
            [[ -S /run/pcscd/pcscd.comm ]] && break
            sleep 0.5
        done
    fi
    if [[ ! -S /run/pcscd/pcscd.comm ]]; then
        [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
        die "pcscd did not start"
    fi

    keys="$(run_as_user age-plugin-yubikey --list 2>/dev/null || true)"
    if ! grep -Fxf "$REPO_DIR/admin.pub" <<< "$keys" >/dev/null; then
        [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
        die "YubiKey not detected or not enrolled. Replug it and rerun this script."
    fi

    if ! run_as_user bash -c '
        mkdir -p "$HOME/.config/sops/age"
        age-plugin-yubikey --identity > "$HOME/.config/sops/age/admin-identity.txt"
        chmod 600 "$HOME/.config/sops/age/admin-identity.txt"
    '; then
        [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
        die "could not generate the YubiKey identity; replug and rerun."
    fi

    if ! run_as_user bash -c 'cd "$DOTFILES_DIR" && ./setup.sh enroll-host'; then
        [[ -n "$pid" ]] && kill "$pid" 2>/dev/null || true
        die "host enrollment failed (YubiKey PIN/touch or admin identity). Replug and rerun with a TTY."
    fi
    run_as_user bash -c 'cd "$DOTFILES_DIR" && ./setup.sh host-overlay' ||
        die "host overlay failed"

    if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    log "host enrollment complete"
}

locate_repo
create_templates
validate_identity

[[ "${1:-}" == "--post-install" ]] && {
    ( cd "$REPO_DIR" && ansible-playbook -i localhost, -c local ansible/post-install.yml \
        -e "@$IDENTITY" )
    log "post-install packages complete"
    exit 0
}

[[ "${1:-}" == "--enroll-only" ]] && {
    enroll_host
    exit 0
}

load_secrets
install_ansible
write_secrets

log "provisioning core system"
( cd "$REPO_DIR" && ansible-playbook -i localhost, -c local ansible/provision.yml \
    -e "@$IDENTITY" -e "@$SECRETS" \
    -e "in_chroot=$(in_chroot && echo true || echo false)" \
    -e "ssh_keys_file=$SSH_KEYS" \
    -e "repo_dir=$REPO_DIR" )

enroll_host
shred -u "$CREDS" "$WIFI" 2>/dev/null || true

log "provisioning complete"
if [[ "$ENROLL_HOST" == "true" ]]; then
    log "review and commit the staged host registration in /home/$TARGET_USER/dotfiles"
else
    log "host enrollment skipped; run this script with --enroll-only after plugging a YubiKey"
fi
log "reboot into the installed system"
