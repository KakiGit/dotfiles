#!/bin/fish

# The sandbox mounts a masked host devtmpfs at /host-dev. Make the ESP tty
# local to esptool under the expected /dev name; the target can appear later.
if test -e /host-dev/null
    for n in 0 1 2 3 4 5 6 7
        sudo -n ln -sfn /host-dev/ttyACM$n /dev/ttyACM$n
    end
end

bash -c "$(curl -fsSL https://raw.githubusercontent.com/KakiGit/dotfiles/refs/heads/master/setup.sh)" || true
curl -LsSf https://astral.sh/uv/install.sh | sh
# curl -fsSL https://opencode.ai/install | bash
npm install -g @opencode/cli
curl -sL https://raw.githubusercontent.com/jorgebucaran/fisher/main/functions/fisher.fish | source && fisher install jorgebucaran/fisher
fisher install jorgebucaran/nvm.fish
nvm install latest

exec sleep infinity
