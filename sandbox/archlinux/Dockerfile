FROM archlinux:latest

RUN pacman -Syu --noconfirm && \
    pacman -S --noconfirm sudo curl fish neovim tzdata \
    starship git cmake make pyenv \
    zoxide fastfetch lazygit yazi \
    which catatonit wl-clipboard \
    openssh base-devel bat btop ffmpeg libxcb mesa glib2 \
    fd firefox less noto-fonts-emoji android-tools scrcpy \
    gnupg pcsclite ccid opensc yubikey-manager \
    vulkan-icd-loader vulkan-tools zenity \
    fcitx5 fcitx5-gtk fcitx5-qt fcitx5-rime fcitx5-chinese-addons dbus adobe-source-han-sans-cn-fonts noto-fonts-emoji \
    fcitx5-configtool rime-double-pinyin \
    && \
    rm -rf /var/cache/pacman/pkg/*

# D-Bus requires a machine-id; needed so fcitx5 can register org.fcitx.Fcitx5
# (which WeChat's Qt input-context plugin talks to).
RUN [ -s /etc/machine-id ] || (cat /proc/sys/kernel/random/uuid | tr -d - > /etc/machine-id)

ARG USERNAME=kaki
ARG USER_UID=1000
ARG USER_GID=1000

RUN groupadd -g ${USER_GID} ${USERNAME} && \
    useradd -m -u ${USER_UID} -g ${USER_GID} -s /bin/bash ${USERNAME} && \
    echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" >> /etc/sudoers

COPY entrypoint.fish /entrypoint.fish
RUN chmod +x /entrypoint.fish

USER ${USERNAME}
WORKDIR /home/${USERNAME}

# yay is not in the official repos; build it from the AUR as the sandbox user
# (makepkg refuses root). Build in /tmp so nothing leaks into the user's home.
RUN git clone https://aur.archlinux.org/yay-bin.git /tmp/yay-bin && \
    (cd /tmp/yay-bin && makepkg -si --noconfirm) && \
    rm -rf /tmp/yay-bin

# WeChat lives in /opt/wechat; bake it in so container recreation keeps it.
# yay also pulls the hard dependency libvlc.
RUN yay -S --noconfirm wechat-bin && \
    rm -rf /home/${USERNAME}/.cache/yay

ENV SANDBOX_IN_CONTAINER=1

CMD ["/usr/bin/catatonit", "--", "/entrypoint.fish"]
