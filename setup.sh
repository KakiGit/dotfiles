#!/bin/bash
set -euo pipefail

DOTFILES_DIR="${DOTFILES_DIR:-${HOME}/dotfiles}"
REPO_URL="https://github.com/KakiGit/dotfiles"
DEFAULT_FEATURES="vim,fish,starship,fzf"
FEATURES="${FEATURES:-$DEFAULT_FEATURES}"

HOST="${DOTFILES_HOST:-$(hostname -s)}"
SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-${HOME}/.config/sops/age/keys.txt}"
SALT_FILE="${DOTFILES_DIR}/salt.sops.yaml"
INDEX_FILE="${DOTFILES_DIR}/index.sops.json"
ADMIN_PUB_FILE="${DOTFILES_DIR}/admin.pub"
ADMIN_IDENTITY_FILE="${SOPS_AGE_KEY_FILE%/*}/admin-identity.txt"
HOSTS_DIR="${DOTFILES_DIR}/hosts"
HOST_ID_LEN=16

declare -A FEATURE_BINARIES=(
    [vim]="cmake make"
    [nvim]="nvim"
    [fish]="fish"
    [starship]="starship"
    [fzf]="git"
    [zsh]="zsh"
    [tmux]="tmux python3"
    [i3]="i3"
    [sway]="sway"
    [hypr]="Hyprland"
    [waybar]="waybar"
    [terminator]="terminator"
    [i3blocks]="i3blocks"
    [ghostty]="ghostty"
    [wofi]="wofi"
    [fcitx5]="fcitx5"
    [pulse]="pulseaudio pactl"
    [pipewire]="pipewire pactl"
    [sandbox]="python3"
    [smb]="systemd-escape"
)

_git_clone_or_rebase() {
    local repo_url="$1"
    local target_dir="$2"
    local depth="${3:-}"

    if [[ -d "${target_dir}/.git" ]]; then
        git -C "${target_dir}" pull --rebase
    else
        if [[ -n "$depth" ]]; then
            git clone --depth "$depth" "$repo_url" "$target_dir"
        else
            git clone "$repo_url" "$target_dir"
        fi
    fi
}

_link_config() {
    local source="$1"
    local target="$2"

    if [[ -e "${target}" && ! -L "${target}" ]]; then
        local backup="${target}.bak.$(date +%s)"
        mv "${target}" "${backup}"
        echo "Backed up ${target} -> ${backup}"
    fi

    ln -snf "${source}" "${target}"
}

_scaffold_config() {
    local template="$1"
    local target="$2"

    if [[ -e "${target}" ]]; then
        return 0
    fi

    cp "${template}" "${target}"
    echo "Created ${target} (edit it for machine-specific settings)"
}

_require_bins() {
    local bin
    for bin in "$@"; do
        if ! command -v "${bin}" &> /dev/null; then
            echo "${bin} is required for encrypted host configs" >&2
            exit 1
        fi
    done
}

_require_sops() {
    _require_bins sops age-keygen
}

_sops() {
    (cd "${DOTFILES_DIR}" && sops "$@")
}

_load_salt() {
    _sops --decrypt --extract '["salt"]' "${SALT_FILE}"
}

_host_id() {
    local host="${1:-${HOST}}" salt
    salt="$(_load_salt)" || return 1
    if command -v python3 &> /dev/null; then
        DOTFILES_SALT="${salt}" DOTFILES_HOST="${host}" DOTFILES_HOST_ID_LEN="${HOST_ID_LEN}" \
            python3 -c 'import os,hmac,hashlib,base64; s=os.environ["DOTFILES_SALT"].encode(); h=os.environ["DOTFILES_HOST"].encode(); n=int(os.environ["DOTFILES_HOST_ID_LEN"]); print(base64.b32encode(hmac.new(s,h,hashlib.sha256).digest()).decode().lower().rstrip("=")[:n])'
    else
        printf '%s' "${host}" \
            | openssl dgst -sha256 -hmac "${salt}" -binary \
            | base32 | tr 'A-Z' 'a-z' | tr -d '=' | cut -c1-"${HOST_ID_LEN}"
    fi
}

_sops_decrypt_to() {
    local src="$1"
    local target="$2"
    local -a args=()
    case "${src}" in
        *.sops.yaml) args=(--output-type yaml) ;;
        *.sops.json) args=(--output-type json) ;;
        *.sops.env)  args=(--output-type dotenv) ;;
        *.sops.ini)  args=(--output-type ini) ;;
        *)           args=(--input-type binary --output-type binary) ;;
    esac
    _sops "${args[@]}" --decrypt "${src}" > "${target}.tmp.$$"
    mv "${target}.tmp.$$" "${target}"
}

_host_overlay_enabled() {
    [[ -z "${SKIP_HOST_OVERLAY:-}" ]] &&
        [[ -z "${SANDBOX_IN_CONTAINER:-}" || -n "${DOTFILES_HOST_OVERLAY:-}" ]]
}

_setup_host_overlay() {
    local features="${1// /}"
    if ! _host_overlay_enabled; then
        echo "sandbox: skipping encrypted host overlay"
        return 0
    fi

    _require_sops

    if [[ ! -f "${SALT_FILE}" ]]; then
        echo "No ${SALT_FILE}; skipping host overlay"
        return 0
    fi
    _register_host

    local id host_root
    id="$(_host_id)"
    host_root="${HOSTS_DIR}/${id}"

    if [[ ! -d "${host_root}" ]]; then
        echo "No host config for id ${id} (host ${HOST}); nothing to overlay"
        return 0
    fi

    echo "Applying host overlay ${id} (host ${HOST})..."
    local src rel target mode app
    while IFS= read -r -d '' src; do
        rel="${src#"${host_root}/"}"
        app="${rel%%/*}"
        case ",${features}," in
            *,${app},*) ;;
            *) continue ;;
        esac
        target="${HOME}/.config/${rel%.sops}"
        case "${rel}" in
            secrets/*|*/secrets/*) mode="600" ;;
            *) mode="644" ;;
        esac
        mkdir -p "$(dirname "${target}")"
        _sops_decrypt_to "${src}" "${target}"
        chmod "${mode}" "${target}"
        echo "  ${rel} -> ${target}"
    done < <(find "${host_root}" -type f -name '*.sops' -print0 | sort -z)
}

_bootstrap_identity() {
    _require_sops
    if [[ -f "${SOPS_AGE_KEY_FILE}" ]]; then
        echo "Age key already exists at ${SOPS_AGE_KEY_FILE}"
    else
        mkdir -p "$(dirname "${SOPS_AGE_KEY_FILE}")"
        umask 077
        age-keygen -o "${SOPS_AGE_KEY_FILE}"
        echo "Created ${SOPS_AGE_KEY_FILE}"
    fi
    echo "Host public key:"
    age-keygen -y "${SOPS_AGE_KEY_FILE}"
}

_load_admin_pubkeys() {
    _admin_pubkeys=()
    local pub

    if [[ -f "${ADMIN_PUB_FILE}" ]]; then
        while IFS= read -r pub; do
            if [[ -n "${pub}" ]]; then
                _admin_pubkeys+=("${pub}")
            fi
        done < "${ADMIN_PUB_FILE}"
    else
        _admin_pubkeys=("$(age-keygen -y "${SOPS_AGE_KEY_FILE%/*}/admin-keys.txt")")
    fi
}

_load_host_pubkeys() {
    _host_pubkeys=()
    local dir
    for dir in "${HOSTS_DIR}"/*/; do
        if [[ -f "${dir}pubkey" ]]; then
            _host_pubkeys+=("$(< "${dir}pubkey")")
        fi
    done
}

_emit_creation_rule() {
    local regex="$1"
    shift

    printf "  - path_regex: '%s'\n" "${regex}"
    printf '    key_groups:\n      - age:\n'
    local key
    for key in "$@"; do
        printf '          - %s\n' "${key}"
    done
}

_gen_sops_config() {
    local dir id
    _load_host_pubkeys
    _load_admin_pubkeys

    {
        printf '# Generated by setup.sh gen-sops-config; do not edit by hand.\n'
        printf 'creation_rules:\n'
        _emit_creation_rule '(^|/)salt\.sops\.yaml$' "${_admin_pubkeys[@]}" "${_host_pubkeys[@]}"
        _emit_creation_rule '(^|/)index\.sops\.json$' "${_admin_pubkeys[@]}"
        for dir in "${HOSTS_DIR}"/*/; do
            if [[ -f "${dir}pubkey" ]]; then
                id="$(basename "${dir}")"
                _emit_creation_rule "(^|/)hosts/${id}/" "${_admin_pubkeys[@]}" "$(< "${dir}pubkey")"
            fi
        done
    } > "${DOTFILES_DIR}/.sops.yaml"

    echo "Wrote .sops.yaml"
}

_update_index() {
    local action="$1" id="$2" hostname="${3:-}" plaintext
    plaintext="$(mktemp)"

    if [[ -f "${INDEX_FILE}" ]]; then
        _sops --output-type json --decrypt "${INDEX_FILE}" > "${plaintext}"
    else
        printf '{}\n' > "${plaintext}"
    fi

    python3 - "${plaintext}" "${action}" "${id}" "${hostname}" <<'PY'
import json
import sys

path, action, host_id, hostname = sys.argv[1:5]
data = json.load(open(path))
if action == "add":
    data[host_id] = hostname
elif action == "remove":
    data.pop(host_id, None)
json.dump(data, open(path, "w"), indent=2, sort_keys=True)
PY

    _sops --input-type json --output-type json --encrypt --filename-override "${INDEX_FILE}" \
        "${plaintext}" > "${INDEX_FILE}.new"
    mv "${INDEX_FILE}.new" "${INDEX_FILE}"
    rm -f "${plaintext}"
}

_add_host() {
    local hostname="${1:-}" pubkey="${2:-}"
    if [[ -z "${hostname}" || -z "${pubkey}" ]]; then
        echo "usage: setup.sh add-host <hostname> <age-pubkey>" >&2
        exit 1
    fi

    local id
    id="$(_host_id "${hostname}")"

    mkdir -p "${HOSTS_DIR}/${id}"
    printf '%s\n' "${pubkey}" > "${HOSTS_DIR}/${id}/pubkey"
    _gen_sops_config
    _update_index add "${id}" "${hostname}"
    _sops updatekeys --yes "${SALT_FILE}"

    echo "Registered '${hostname}' as ${id}."
    echo "Commit .sops.yaml, hosts/${id}/pubkey, salt.sops.yaml and index.sops.json"
}

_select_admin_identity() {
    local admin_key="${SOPS_AGE_KEY_FILE%/*}/admin-keys.txt"

    if [[ -s "${ADMIN_IDENTITY_FILE}" ]]; then
        _require_bins age-plugin-yubikey
        _admin_identity="${ADMIN_IDENTITY_FILE}"
    elif [[ -s "${admin_key}" ]]; then
        chmod 600 "${admin_key}"
        _admin_identity="${admin_key}"
    else
        return 1
    fi
}

_register_host() {
    local host_pub

    if _host_id &> /dev/null; then
        echo "Host ${HOST} is already registered"
        return 0
    fi

    if ! _select_admin_identity; then
        echo "Host ${HOST} is not registered yet and no admin identity was found." >&2
        echo "Plug in an enrolled YubiKey and run:" >&2
        echo "  age-plugin-yubikey --identity > ${ADMIN_IDENTITY_FILE}" >&2
        echo "or place the admin key at ${SOPS_AGE_KEY_FILE%/*}/admin-keys.txt (removed after registration)." >&2
        exit 1
    fi

    _require_bins python3

    echo "Registering host ${HOST} using ${_admin_identity}..."
    _bootstrap_identity
    host_pub="$(age-keygen -y "${SOPS_AGE_KEY_FILE}")"

    (
        export SOPS_AGE_KEY_FILE="${_admin_identity}"
        _add_host "${HOST}" "${host_pub}"
    )

    if [[ "${_admin_identity}" != "${ADMIN_IDENTITY_FILE}" ]]; then
        shred -u "${_admin_identity}" 2> /dev/null || rm -f "${_admin_identity}"
        echo "Admin key removed from ${_admin_identity}"
    fi
}

_enroll_host() {
    _require_sops
    _require_bins age-plugin-yubikey git

    if [[ ! -s "${ADMIN_IDENTITY_FILE}" ]]; then
        mkdir -p "$(dirname "${ADMIN_IDENTITY_FILE}")"
        age-plugin-yubikey --identity > "${ADMIN_IDENTITY_FILE}"
        chmod 600 "${ADMIN_IDENTITY_FILE}"
    fi

    _register_host

    local id
    id="$(_host_id)"
    git -C "${DOTFILES_DIR}" add .sops.yaml salt.sops.yaml index.sops.json "hosts/${id}/pubkey"
    echo "Staged registration for ${id}."
    echo "Review and commit:"
    echo "  git -C ${DOTFILES_DIR} commit -m 'register host ${id}'"
    echo "  git -C ${DOTFILES_DIR} push"
}

_rekey_host() {
    local hostname="${1:-${HOST}}"
    local host_key="${SOPS_AGE_KEY_FILE}"
    local id pub file

    _require_bins python3

    if ! _select_admin_identity; then
        echo "No admin identity found for re-keying ${hostname}." >&2
        exit 1
    fi

    if ! id="$(
        export SOPS_AGE_KEY_FILE="${_admin_identity}"
        _host_id "${hostname}"
    )"; then
        echo "Could not resolve host '${hostname}' (salt is not decryptable)." >&2
        exit 1
    fi

    if [[ ! -d "${HOSTS_DIR}/${id}" ]]; then
        echo "Host '${hostname}' (${id}) is not registered; use add-host or register-host." >&2
        exit 1
    fi

    _bootstrap_identity
    pub="$(age-keygen -y "${host_key}")"

    (
        export SOPS_AGE_KEY_FILE="${_admin_identity}"
        _add_host "${hostname}" "${pub}"
        while IFS= read -r -d '' file; do
            _sops updatekeys --yes "${file}"
        done < <(find "${HOSTS_DIR}/${id}" -type f -name '*.sops' -print0)
    )

    echo "Re-keyed hosts/${id} to ${pub}."
}

_scaffold() {
    local rel="${1:-}"
    if [[ -z "${rel}" ]]; then
        echo "usage: setup.sh scaffold <app/relative/path>" >&2
        exit 1
    fi

    local template="${DOTFILES_DIR}/${rel}.example"
    local target="${HOSTS_DIR}/$(_host_id)/${rel}.sops"

    if [[ ! -f "${template}" ]]; then
        echo "No template ${template}" >&2
        exit 1
    fi
    if [[ -e "${target}" ]]; then
        echo "${target} already exists" >&2
        return 0
    fi

    mkdir -p "$(dirname "${target}")"
    cp "${template}" "${target}"
    _sops --input-type binary --output-type binary --encrypt --in-place "${target}"
    echo "Created ${target}; edit with: sops ${target}"
}

_secure_admin_key() {
    local admin_file="${SOPS_AGE_KEY_FILE%/*}/admin-keys.txt"
    local output="${1:-${HOME}/Documents/admin-keys.txt.age}"

    if [[ ! -f "${admin_file}" ]]; then
        echo "No admin key at ${admin_file}" >&2
        exit 1
    fi

    mkdir -p "$(dirname "${output}")"
    age -p -o "${output}" "${admin_file}"
    if age -d "${output}" | diff -q - "${admin_file}" > /dev/null; then
        echo "Verified ${output}"
    else
        echo "Verification failed; keeping the plaintext key" >&2
        exit 1
    fi

    echo "Back up ${output} offsite and store the passphrase separately, then run:"
    echo "  shred -u ${admin_file}"
}

_update_all_keys() {
    local identity="$1" file

    while IFS= read -r -d '' file; do
        SOPS_AGE_KEY_FILE="${identity}" _sops updatekeys --yes "${file}"
    done < <(printf '%s\0' "${SALT_FILE}" "${INDEX_FILE}"; find "${HOSTS_DIR}" -type f -name '*.sops' -print0)
}

_enroll_yubikey() {
    local identity_file="${1:-}" serial="${2:-}" identity recipient
    local -a generate_args=(--generate --name dotfiles-admin --touch-policy cached)

    _require_sops
    _require_bins age-plugin-yubikey

    if [[ -z "${identity_file}" ]]; then
        if ! _select_admin_identity; then
            echo "No admin identity found; pass one explicitly or place the admin key at ${SOPS_AGE_KEY_FILE%/*}/admin-keys.txt." >&2
            exit 1
        fi
        identity_file="${_admin_identity}"
    fi
    if [[ ! -s "${identity_file}" ]]; then
        echo "Admin identity ${identity_file} is missing or empty." >&2
        exit 1
    fi
    [[ -n "${serial}" ]] && generate_args+=(--serial "${serial}")

    echo "Plug in the new YubiKey and follow the prompts."
    identity="$(age-plugin-yubikey "${generate_args[@]}")"
    recipient="$(sed -n 's/^# *Recipient: //p' <<< "${identity}")"

    if [[ -z "${recipient}" ]]; then
        echo "No YubiKey identity was generated." >&2
        exit 1
    fi

    if grep -qxF -- "${recipient}" "${ADMIN_PUB_FILE}" 2> /dev/null; then
        echo "Recipient ${recipient} is already enrolled; re-keying."
    else
        printf '%s\n' "${recipient}" >> "${ADMIN_PUB_FILE}"
        mkdir -p "$(dirname "${ADMIN_IDENTITY_FILE}")"
        printf '%s\n' "${identity}" >> "${ADMIN_IDENTITY_FILE}"
        chmod 600 "${ADMIN_IDENTITY_FILE}"
    fi

    _gen_sops_config
    if grep -q 'AGE-PLUGIN-YUBIKEY' "${identity_file}"; then
        echo "Plug in the surviving admin YubiKey, then press Enter to re-key..."
        read -r _
    fi
    _update_all_keys "${identity_file}"

    echo "Enrolled ${recipient} (identity: ${ADMIN_IDENTITY_FILE})."
    echo "Re-keyed all encrypted files using ${identity_file}."
}

_revoke_key() {
    local pub="${1:-}" tmp

    if [[ -z "${pub}" ]]; then
        echo "usage: setup.sh revoke-key <age_pub>" >&2
        exit 1
    fi
    if ! grep -qxF -- "${pub}" "${ADMIN_PUB_FILE}" 2> /dev/null; then
        echo "${pub} is not an admin recipient in ${ADMIN_PUB_FILE}" >&2
        exit 1
    fi
    if ! grep -vxF -- "${pub}" "${ADMIN_PUB_FILE}" | grep -q '^age'; then
        echo "Refusing to revoke the last admin recipient." >&2
        exit 1
    fi

    if ! _select_admin_identity; then
        echo "No admin identity found; plug in a surviving admin YubiKey first." >&2
        exit 1
    fi
    (
        export SOPS_AGE_KEY_FILE="${_admin_identity}"
        _sops --decrypt "${INDEX_FILE}" > /dev/null
    ) || {
        echo "Cannot decrypt ${INDEX_FILE} with ${_admin_identity}; refusing to revoke." >&2
        exit 1
    }

    tmp="$(mktemp)"
    grep -vxF -- "${pub}" "${ADMIN_PUB_FILE}" > "${tmp}"
    mv "${tmp}" "${ADMIN_PUB_FILE}"

    _gen_sops_config
    _update_all_keys "${_admin_identity}"

    if grep -rlaF -- "${pub}" "${ADMIN_PUB_FILE}" "${DOTFILES_DIR}/.sops.yaml" \
        "${SALT_FILE}" "${INDEX_FILE}" "${HOSTS_DIR}" > /dev/null; then
        echo "Revocation incomplete: ${pub} still appears in encrypted files." >&2
        exit 1
    fi

    echo "Revoked ${pub}."
    echo "Commit admin.pub, .sops.yaml, salt.sops.yaml, index.sops.json and hosts/*/*.sops"
}

_check_binaries() {
    local features="$1"
    local -a required=("git" "curl")

    IFS=',' read -ra feature_array <<< "$features"
    for feature in "${feature_array[@]}"; do
        feature=$(echo "$feature" | tr -d ' ')
        if [[ -n "${FEATURE_BINARIES[$feature]:-}" ]]; then
            for bin in ${FEATURE_BINARIES[$feature]}; do
                required+=("$bin")
            done
        fi
    done

    if [[ -f "${SALT_FILE}" ]] && _host_overlay_enabled; then
        required+=("sops" "age-keygen")
    fi

    for req in "${required[@]}"; do
        if ! command -v "${req}" &> /dev/null; then
            echo "${req} is not installed in your machine"
            exit 1
        fi
    done
}

_clone_dotfiles() {
    [[ -n "${SKIP_DOTFILES_UPDATE:-}" ]] && return 0
    if [[ -d "${DOTFILES_DIR}" && ! -d "${DOTFILES_DIR}/.git" ]]; then
        echo "dotfiles directory exists at ${DOTFILES_DIR} but is not a git repo, skipping"
    else
        _git_clone_or_rebase "${REPO_URL}" "${DOTFILES_DIR}"
    fi
}

_setup_vim() {
    mkdir -p ~/.vim_runtime/autoload
    ln -snf "${DOTFILES_DIR}/vim/my_configs.vim" "${HOME}/.vim_runtime/my_configs.vim"
    curl -fLo "${HOME}/.vim_runtime/autoload/plug.vim" --create-dirs \
        https://raw.githubusercontent.com/junegunn/vim-plug/master/plug.vim
}

_setup_fish() {
    mkdir -p ~/.config/fish
    ln -snf "${DOTFILES_DIR}/fish/config.fish" "${HOME}/.config/fish/config.fish"
}

_setup_starship() {
    ln -snf "${DOTFILES_DIR}/starship/starship.toml" "${HOME}/.config/starship.toml"
}

_setup_fzf() {
    _git_clone_or_rebase "https://github.com/junegunn/fzf.git" ~/.fzf 1
    ${HOME}/.fzf/install --all
}

_setup_zsh() {
    sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended
    local zsh_custom="${ZSH_CUSTOM:-~/.oh-my-zsh/custom}"
    _git_clone_or_rebase "https://github.com/bhilburn/powerlevel9k.git" ~/.oh-my-zsh/custom/themes/powerlevel9k
    _git_clone_or_rebase "https://github.com/zsh-users/zsh-syntax-highlighting.git" "${zsh_custom}/plugins/zsh-syntax-highlighting"
    _git_clone_or_rebase "https://github.com/zsh-users/zsh-autosuggestions" "${zsh_custom}/plugins/zsh-autosuggestions"
    mkdir -p ~/.config/zsh/config.d
    ln -snf "${DOTFILES_DIR}/zsh/zshrc" "${HOME}/.zshrc"
}

_setup_tmux() {
    local tmux_config_dir="${XDG_CONFIG_HOME:-${HOME}/.config}/tmux"
    local wk_data_dir="${XDG_DATA_HOME:-${HOME}/.local/share}/tmux/plugins/tmux-which-key"

    mkdir -p "${tmux_config_dir}/config.d"
    ln -snf "${DOTFILES_DIR}/tmux/tmux.conf" "${HOME}/.tmux.conf"

    # which-key menu definition (tmux-which-key reads it from the XDG path)
    mkdir -p "${tmux_config_dir}/plugins/tmux-which-key"
    ln -snf "${DOTFILES_DIR}/tmux/which-key.yaml" \
        "${tmux_config_dir}/plugins/tmux-which-key/config.yaml"

    _git_clone_or_rebase "https://github.com/tmux-plugins/tpm.git" \
        "${HOME}/.tmux/plugins/tpm"
    # Install @plugin entries headlessly (tmux does not need to be running)
    if ! "${HOME}/.tmux/plugins/tpm/bin/install_plugins"; then
        echo "tmux plugins not installed automatically; start tmux and press C-x + I" >&2
    fi

    # Build the which-key menus now so a bad tmux/which-key.yaml fails loudly
    # here instead of silently on first tmux start
    mkdir -p "${wk_data_dir}"
    python3 "${HOME}/.tmux/plugins/tmux-which-key/plugin/build.py" \
        "${tmux_config_dir}/plugins/tmux-which-key/config.yaml" \
        "${wk_data_dir}/init.tmux" ||
        echo "tmux-which-key: could not build menus from tmux/which-key.yaml" >&2
}

_setup_i3() {
    mkdir -p ~/.config/i3/config.d
    ln -snf "${DOTFILES_DIR}/i3/config" "${HOME}/.config/i3/config"
}

_setup_sway() {
    local config_dir="${HOME}/.config/sway/config.d"

    mkdir -p "${config_dir}"
    _link_config "${DOTFILES_DIR}/sway/config" "${HOME}/.config/sway/config"
    _scaffold_config "${DOTFILES_DIR}/sway/config.d/monitor.conf.example" "${config_dir}/monitor.conf"
}

_setup_hypr() {
    mkdir -p ~/.config/hypr/config.d
    ln -snf "${DOTFILES_DIR}/hypr/hyprland.conf" "${HOME}/.config/hypr/hyprland.conf"
}

_setup_waybar() {
    local config_dir="${HOME}/.config/waybar/config.d"
    local scripts_dir="${HOME}/.config/waybar/scripts"

    mkdir -p "${config_dir}" "${scripts_dir}"
    _link_config "${DOTFILES_DIR}/waybar/config" "${HOME}/.config/waybar/config"
    _scaffold_config "${DOTFILES_DIR}/waybar/config.d/local.jsonc.example" "${config_dir}/local.jsonc"
    _link_config "${DOTFILES_DIR}/waybar/style.css" "${HOME}/.config/waybar/style.css"
    _link_config "${DOTFILES_DIR}/waybar/config-hypr" "${HOME}/.config/waybar/config-hypr"
    _link_config "${DOTFILES_DIR}/waybar/style-hypr.css" "${HOME}/.config/waybar/style-hypr.css"
    _link_config "${DOTFILES_DIR}/waybar/scripts/net-speed.sh" "${scripts_dir}/net-speed.sh"
}

_setup_terminator() {
    mkdir -p ~/.config/terminator
    ln -snf "${DOTFILES_DIR}/terminator/config" "${HOME}/.config/terminator/config"
}

_setup_i3blocks() {
    mkdir -p ~/.config/i3blocks
    ln -snf "${DOTFILES_DIR}/i3blocks/config" "${HOME}/.config/i3blocks/config"
    _git_clone_or_rebase "https://github.com/vivien/i3blocks-contrib.git" ~/.config/i3blocks-contrib
}

_setup_nvim() {
    mkdir -p ~/.config
    _link_config "${DOTFILES_DIR}/nvim" "${HOME}/.config/nvim"
}

_setup_ghostty() {
    mkdir -p ~/.config/ghostty/config.d
    ln -snf "${DOTFILES_DIR}/ghostty/config.ghostty" "${HOME}/.config/ghostty/config"
}

_setup_wofi() {
    local config_dir="${HOME}/.config/wofi"
    mkdir -p "${config_dir}"
    _link_config "${DOTFILES_DIR}/wofi/style.css" "${config_dir}/style.css"
    _scaffold_config "${DOTFILES_DIR}/wofi/config.example" "${config_dir}/config"
}

_setup_fcitx5() {
    mkdir -p ~/.local/share/fcitx5
    _link_config "${DOTFILES_DIR}/fcitx5/config" "${HOME}/.config/fcitx5"
    _link_config "${DOTFILES_DIR}/fcitx5/rime" "${HOME}/.local/share/fcitx5/rime"
}

_setup_pulse() {
    mkdir -p ~/.config/pulse
    ln -snf "${DOTFILES_DIR}/pulse/default.pa" "${HOME}/.config/pulse/default.pa"
}

_setup_pipewire() {
    :
}

_setup_wechat() {
    mkdir -p "${HOME}/.local/bin"
    ln -snf "${DOTFILES_DIR}/wechat/wechat.sh" "${HOME}/.local/bin/wechat"
}

_setup_sandbox() {
    chmod +x "${DOTFILES_DIR}/sandbox/sandbox.sh" "${DOTFILES_DIR}/sandbox/sandbox.py"
    ln -sfn "${DOTFILES_DIR}/sandbox" "${HOME}/sandbox"
}

_setup_smb() {
    chmod +x "${DOTFILES_DIR}/smb/smb.sh"
    if [[ -f "${HOME}/.config/smb/mounts.conf" ]]; then
        "${DOTFILES_DIR}/smb/smb.sh"
    else
        echo "smb: no ~/.config/smb/mounts.conf yet; create it with:"
        echo "  setup.sh scaffold smb/mounts.conf && sops-edit.sh smb/mounts.conf"
        echo "  setup.sh scaffold smb/secrets/media && sops-edit.sh smb/secrets/media"
    fi
}

main() {
    _check_binaries "$FEATURES"
    _clone_dotfiles

    IFS=',' read -ra feature_array <<< "$FEATURES"
    for feature in "${feature_array[@]}"; do
        feature=$(echo "$feature" | tr -d ' ')
        if declare -f "_setup_${feature}" > /dev/null; then
            echo "Setting up ${feature}..."
            "_setup_${feature}"
        else
            echo "Warning: Unknown feature '${feature}'"
        fi
    done

    echo "Done!"

    _setup_host_overlay "${FEATURES}"
}

case "${1:-}" in
    "")
        main
        ;;
    host-id)
        _require_sops
        _host_id
        ;;
    host-overlay)
        _setup_host_overlay "${FEATURES}"
        ;;
    bootstrap-identity)
        _bootstrap_identity
        echo "Send this key to an existing machine, then run: setup.sh add-host <hostname> <age-pubkey>"
        ;;
    register-host)
        _require_sops
        _register_host
        ;;
    enroll-host)
        _enroll_host
        ;;
    rekey-host)
        _require_sops
        _rekey_host "${2:-}"
        ;;
    scaffold)
        _require_sops
        _scaffold "${2:-}"
        ;;
    add-host)
        _require_sops
        if [[ -s "${ADMIN_IDENTITY_FILE}" ]]; then
            export SOPS_AGE_KEY_FILE="${ADMIN_IDENTITY_FILE}"
            _require_bins age-plugin-yubikey
        fi
        _add_host "${2:-}" "${3:-}"
        ;;
    revoke-key)
        _require_sops
        _revoke_key "${2:-}"
        ;;
    gen-sops-config)
        _require_sops
        _gen_sops_config
        ;;
    enroll-yubikey)
        _enroll_yubikey "${2:-}" "${3:-}"
        ;;
    secure-admin-key)
        _secure_admin_key "${2:-}"
        ;;
    *)
        echo "Usage: setup.sh [host-id|host-overlay|register-host|enroll-host|bootstrap-identity|scaffold <path>|add-host <hostname> <age-pubkey>|revoke-key <age_pub>|rekey-host [hostname]|gen-sops-config|enroll-yubikey [admin-identity] [serial]|secure-admin-key <outfile>]" >&2
        exit 1
        ;;
esac
