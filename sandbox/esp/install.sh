#!/usr/bin/env bash
set -euo pipefail

here="$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)"

sudo install -m644 "$here/60-usb-serial.rules" /etc/udev/rules.d/60-usb-serial.rules

# Remove the obsolete host-side ESP mount/mask introduced by earlier versions.
sudo systemctl disable --now run-espdev.mount esp-host-dev-mask.service 2>/dev/null || true
sudo rm -f /etc/systemd/system/multi-user.target.wants/run-espdev.mount
sudo rm -f /etc/systemd/system/multi-user.target.wants/esp-host-dev-mask.service
sudo rm -f /etc/systemd/system/run-espdev.mount /etc/systemd/system/esp-host-dev-mask.service
sudo rm -f /usr/local/lib/esp-host-dev-mask
sudo systemctl daemon-reload

sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=tty

echo "ESP udev rule installed; host-side ESP mount/mask removed."
echo "Verify: getfacl -cp /dev/ttyACM0"
