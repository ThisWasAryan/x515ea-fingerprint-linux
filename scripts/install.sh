#!/usr/bin/env bash
set -Eeuo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_ROOT="${BUILD_ROOT:-/var/tmp/elan3087-build}"
PREFIX="/opt/elan3087"
LIBDIR="$PREFIX/lib"
DROPIN="/etc/systemd/system/fprintd.service.d/90-elan3087.conf"
MODPROBE_FILE="/etc/modprobe.d/elanspi-fingerprint.conf"
UDEV_DST="/etc/udev/rules.d/99-elan3087-spi.rules"
INITRAMFS_MODULES="/etc/initramfs-tools/modules"

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo $REPO_DIR/scripts/install.sh" >&2
  exit 1
fi

LIBRARY="$BUILD_ROOT/build/libfprint/libfprint-2.so.2.0.0"
if [[ ! -f "$LIBRARY" ]]; then
  if command -v apt-get >/dev/null 2>&1; then
    echo "==> Installing build dependencies (apt)"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      git meson ninja-build build-essential pkg-config \
      libglib2.0-dev libgusb-dev libgudev-1.0-dev libudev-dev \
      libpixman-1-dev libcairo2-dev libnss3-dev \
      libpolkit-gobject-1-dev libsystemd-dev libopencv-dev doctest-dev
  fi

  echo "==> Building libfprint + SIGFM + ELAN7001/04F3:3087 press mode"
  BUILD_ROOT="$BUILD_ROOT" "$REPO_DIR/scripts/build.sh"
fi

echo "==> Installing isolated library in $LIBDIR"
install -d -m 0755 "$LIBDIR"
install -m 0755 "$LIBRARY" "$LIBDIR/libfprint-2.so.2.0.0"
ln -sfn libfprint-2.so.2.0.0 "$LIBDIR/libfprint-2.so.2"
ln -sfn libfprint-2.so.2 "$LIBDIR/libfprint-2.so"

echo "==> Configuring fprintd systemd drop-in ($DROPIN)"
install -d -m 0755 "$(dirname "$DROPIN")"
cat > "$DROPIN" <<'EOF'
[Service]
Environment="LD_LIBRARY_PATH=/opt/elan3087/lib"
Restart=on-failure
RestartSec=1s
EOF
chmod 0644 "$DROPIN"

if ! grep -rq "ELAN7001" /lib/udev/rules.d/ /usr/lib/udev/rules.d/ /etc/udev/rules.d/ 2>/dev/null; then
  echo "==> Installing spidev udev rule ($UDEV_DST)"
  install -m 0644 "$REPO_DIR/udev/99-elan-spi.rules" "$UDEV_DST"
  udevadm control --reload-rules
  udevadm trigger --subsystem-match=spi || true
fi

BUFSIZ_NOW="$(cat /sys/module/spidev/parameters/bufsiz 2>/dev/null || echo 0)"
if [[ "$BUFSIZ_NOW" -lt 32768 ]]; then
  echo "==> Configuring spidev buffer size (65536)"
  printf 'options spidev bufsiz=65536\n' > "$MODPROBE_FILE"
  chmod 0644 "$MODPROBE_FILE"
  if [[ -f "$INITRAMFS_MODULES" ]]; then
    grep -qx 'idma64' "$INITRAMFS_MODULES" || echo 'idma64' >> "$INITRAMFS_MODULES"
    grep -qx 'spidev' "$INITRAMFS_MODULES" || echo 'spidev' >> "$INITRAMFS_MODULES"
    update-initramfs -u -k "$(uname -r)"
  fi
  echo "NOTE: Reboot once if /sys/module/spidev/parameters/bufsiz is still < 32768."
else
  echo "==> spidev bufsiz is already $BUFSIZ_NOW (>= 32768); keeping existing config"
fi

systemctl daemon-reload
systemctl restart fprintd

echo "Installed and restarted fprintd with press-mode libfprint ($LIBDIR)."
