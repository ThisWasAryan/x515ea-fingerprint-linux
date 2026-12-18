#!/usr/bin/env bash
set -Eeuo pipefail

DROPIN="/etc/systemd/system/fprintd.service.d/90-elan3087.conf"
PREFIX="/opt/elan3087"
MODPROBE_FILE="/etc/modprobe.d/elanspi-fingerprint.conf"
UDEV_DST="/etc/udev/rules.d/99-elan3087-spi.rules"

if [[ $EUID -ne 0 ]]; then
  echo "Run with sudo: sudo $0" >&2
  exit 1
fi

rm -f "$DROPIN"
rmdir --ignore-fail-on-non-empty "$(dirname "$DROPIN")" 2>/dev/null || true
rm -rf "$PREFIX"
rm -f "$MODPROBE_FILE" "$UDEV_DST"

systemctl daemon-reload
systemctl restart fprintd

echo "Rolled back fprintd to distribution libfprint."
