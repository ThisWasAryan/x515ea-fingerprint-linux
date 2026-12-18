# ASUS VivoBook X515EA Fingerprint Driver for Linux

Working Linux (`libfprint` + `fprintd`) press-mode driver for the **square lie-flat ELAN SPI fingerprint sensor** (`ELAN7001` / `04F3:3087` / `eFSA80SC 80×80`), tested on **ASUS VivoBook X515EA** (Linux Mint / Ubuntu 24.04, kernel 7.0).

This library is installed in `/opt/elan3087/lib` and loaded **only by `fprintd`** via a systemd drop-in—your distribution's `libfprint` package stays untouched and rollback takes one command.

![ELAN eFSA80SC noise rejection and ridge enhancement pipeline](assets/processing_pipeline.png)

---

## Why Square / Lie-Flat ELAN SPI Sensors Fail on Stock Linux

On laptops like the VivoBook X515EA, the fingerprint reader is **not a USB device** (`lsusb` will not show it). It sits on the **SPI bus** (`ELAN7001` → `/dev/spidev0.0`) and resets through the companion I2C touchpad HID device (`04F3:3087` → `/dev/hidraw0`).

Stock `libfprint` detects the sensor and calibrates it, yet fails in practice for four reasons:

1. **Forced swipe mode on an area sensor:** Upstream `elanspi` exposes `FP_SCAN_TYPE_SWIPE`, crops frames to `43` rows (`ELANSPI_MAX_FRAME_HEIGHT`), and discards stationary frames (`ELANSPI_MIN_FRAME_TO_FRAME_DIFF`). Pressing flat on the square sensor immediately triggers `swipe too short`.
2. **Row/column SPI banding + zero-clamping:** ELAN SPI sensors exhibit strong horizontal and vertical baseline drift across reads. Stock `elanspi_correct_with_bg()` clamps negative `raw - bg` values to `0` *before* contrast stretching, flattening ridges in dark bands and amplifying grid/stripe artifacts that hijack keypoint detection.
3. **Heavy blurring + NBIS failure:** NBIS/Bozorth3 cannot reliably match `80×80` captures, and a `7×7` (`σ = 1.2`) blur combined with SIFT's initial `σ = 1.6` smears out ~7–9 px fingerprint ridges.
4. **One-way SIFT asymmetry:** `sigfm_match_score()` uses Lowe's ratio test in one direction (`template → probe`). Because `80×80` overlap varies across presses, one direction often scores `< 80` even when the reverse scores `> 200` (e.g. `78` vs `783` on the same genuine press).

---

## What This Fix Does

Patch: [patches/0001-elan3087-press-mode.patch](patches/0001-elan3087-press-mode.patch) (applied on top of `goodix-fp-linux-dev/libfprint` commit `07306bbc9256942595e31fb0f407b364ffa24d07`).

1. **Fixed-stride HV SPI frame parsing (`elanspi_capture_hv_image_handler`):**
   - `eFSA80SC` transmits rows at an exact `162`-byte stride (`width × 2 + 2` `0xff` bytes). Upstream `elanspi` stripped *all* `0xff` bytes across the buffer, byte-swapping and corrupting the rest of the frame whenever a real pixel's low byte equaled `0xff`. Validated fixed-stride decoding eliminates that corruption.
2. **True press-mode state machine (`FP_SCAN_TYPE_PRESS`):**
   - Enables `ELANSPI_PRESS_MODE` for `ELAN7001` + `04F3:3087` and captures full `80×80` frames (`16` enrollment stages).
   - Waits `100 ms` settle after finger-down, captures two frames, and re-checks `elanspi_guess_image() == ELANSPI_GUESS_FINGERPRINT` before reporting finger-on and submitting (preventing half-lifted/empty captures from polluting the template).
   - Dispatches cleanly on `self->sensor_id == 0xe` (`elanspi_capture_hv_handler` vs `elanspi_capture_old_handler`).
3. **Signed raw-space destriping (`elanspi_process_full_frame`):**
   - Computes signed `raw - bg` differences (no premature `0`-clamping), subtracts row means and column means in signed space to strip SPI banding, and stretches the `2nd–98th` percentiles to `0–255` without heavy `7×7` blurring.
4. **Capture quality gate + ridge enhancement + tuned SIGFM (`sigfm.cpp` / `fp-image.c`):**
   - Rejects skewed, partial-contact, or banding-noise captures using 2D DFT ridge-band energy (`≥ 20%`), horizontal/vertical axis noise ratio (`≤ 68%`), and 4-quadrant destriped contrast (`≥ 24.0`), returning `retry-scan` instead of polluting enrollment templates.
   - For small sensors (`≤ 120×120`), applies a light `3×3` (`σ = 0.85`) denoise, Gaussian high-pass filtering (`σ = 5.0`), `CLAHE` (`clipLimit = 2.0`, `8×8` grid), and SIFT ridge tuning (`contrastThreshold = 0.025`, `edgeThreshold = 20.0`, `σ = 1.4`).
5. **Sub-pixel SIGFM + similarity RANSAC + aligned overlap NCC + mosaic fallback (`sigfm.cpp` / `fpi-print.c`):**
   - Evaluates symmetric **sub-pixel `Point2f` SIGFM** (`ratio = 0.77`, `length/angle tol = 0.07`, `min_match = 4`), orientation-preserving similarity **RANSAC** (`cv::estimateAffinePartial2D`, `scale ∈ [0.88, 1.12]`, `|rotation| ≤ 35°`, spatially distinct inliers `≥ 3 px` apart), and warped **aligned-overlap NCC**.
   - Accepts immediately on a strong single-sample lock (`SIGFM ≥ 120`, `inliers ≥ 6`, `NCC ≥ 0.42`, `overlap ≥ 1200 px`), via two-sample consensus (`top1: 60 / 5 / 0.40 / 1200` + `top2: 30 / 4 / 0.35 / 1000`), or against an automatically stitched **verified mosaic** of overlapping enrolled frames (`120 / 6 / 0.42 / 1400`).
   - Legacy stored prints without embedded enhanced frames remain supported via symmetric `sigfm_match_score()` fallback (`score ≥ 80` or `25 / 15 / sum ≥ 45`); re-enrolling enables full NCC and mosaic matching.

### Measured Results (ASUS VivoBook X515EA)
- **Before destriping / tuning:** Raw `80×80` captures scored `0/0` against each other due to horizontal/vertical banding; `verify` succeeded ~1/5 times, and noisy/skewed frames (`ridge=0.011`, `axis=0.890`, `std=6.85`, `401` false SIFT keypoints) polluted enrollment.
- **After quality gate + destriping + DoG/CLAHE + RANSAC/NCC:**
  - Direct verification on overlapping `80×80` presses locks **`76`** spatially distinct RANSAC inliers (`SIGFM = 3,887,594`, warped overlap `NCC = 0.919`, `4,676 px` overlap).
  - Multi-sample mosaicking stitches **`58/67`** quality captures into a **`426×309 px`** composite map (`2,734` keypoints), locking single live `80×80` presses with **`63`** RANSAC inliers (`SIGFM = 1,810,811`, `NCC = 0.866`).
  - `0` false positives across mirrored `80×80` adversarial probes and wrong-finger checks.

> **About the visualizations below:** To inspect raw/destriped `80×80` frames, tune thresholds, and build composite panoramas without relying on primary enrolled templates, these images were produced using a separate standalone GTK3 visual testing application built on top of the patched `libfprint` capture API (`fp_device_capture_sync`) with OpenCV in continuous auto-enroll loop mode using a non-enrolled test sample. Its mosaic stitcher aligns overlapping tiles using symmetric `SIFT` RANSAC, `2×` upscaled `AKAZE` RANSAC, and rotated template `NCC` verification.

![Direct sample verification with 76 RANSAC inlier match lines](assets/ransac_matching.png)

![Verified 58-capture fingertip mosaic matched against a single 80x80 probe](assets/verified_mosaic.png)

---

## Check If Your Laptop Matches

Run:
```bash
ls /sys/bus/spi/devices/ | grep -i ELAN
grep -i '^HID_ID' /sys/bus/hid/devices/*/uevent | grep -i 04F3
cat /sys/module/spidev/parameters/bufsiz
```

- **Exact match (`X515EA`):** `spi-ELAN7001:00` and `HID_ID=0018:000004F3:00003087` (`bufsiz >= 32768`).
- **Other lie-flat / square ELAN SPI laptops (`ELAN7001` / `ELAN70A1` + another `04F3:XXXX` PID):**
  1. Find your touchpad HID PID from the `grep` above (e.g., `0x3212`, `0x30c6`, `0x3057`, etc.).
  2. Check which sensor chip you have by running `G_MESSAGES_DEBUG=all /usr/libexec/fprintd -t` briefly and looking for `found sensor ID ... => [eFSA...]`.
  3. Add `| ELANSPI_PRESS_MODE` to your PID's entry in `libfprint/drivers/elanspi.h` (inside the patch) and rebuild. Note: `eFSA80SC` (`0xe`) and older square sensors like `eFSA96SA` (`0x6`) / `eFSA80SA` (`0xc`) are both dispatched in `elanspi_press_capture_ssm_handler`.

---

## Build & Install (Ubuntu / Debian / Linux Mint)

```bash
git clone https://github.com/ThisWasAryan/x515ea-fingerprint-linux.git
cd x515ea-fingerprint-linux
chmod +x scripts/*.sh
sudo ./scripts/install.sh
```

> **Note:** If `spidev` previously had the kernel default `bufsiz=4096`, `install.sh` configures `bufsiz=65536` and updates `initramfs`; reboot once so `cat /sys/module/spidev/parameters/bufsiz` prints `65536` (or `≥ 32768`).

### Manual Build Only (Other Distros)
Install `git`, `meson`, `ninja`, `pkg-config`, `glib2`, `gusb`, `gudev`, `libudev`, `pixman`, `cairo`, `nss`, `polkit`, `systemd`, `opencv` (`>= 4.5`), and `doctest` development packages, then run:
```bash
./scripts/build.sh
```
This builds `/var/tmp/elan3087-build/build/libfprint/libfprint-2.so.2.0.0` and runs `sigfm-tests` (`7/7` tests).

---

## Enroll & Verify

> **Tip:** Close GUI fingerprint managers (`fingwit` on Linux Mint, GNOME Settings → Users) before running CLI commands—otherwise `fprintd` will report `Device was already claimed`.

1. **Enroll (16 flat presses):** Place your finger **flat** on the square sensor (do not swipe), hold briefly (~0.5–1 s), and lift completely between each press:
   ```bash
   fprintd-enroll -f right-index-finger
   ```
2. **Verify (and test a wrong finger to confirm `verify-no-match`):**
   ```bash
   fprintd-verify -f right-index-finger
   ```
3. **PAM (`sudo` / lock screen):** On Ubuntu/Mint, enable `Fingerprint authentication` via `sudo pam-auth-update` (if not already enabled by `fprintd` / `fingwit`).

---

## Rollback / Uninstall

To revert `fprintd` back to your distribution's stock `libfprint`:
```bash
sudo ./scripts/rollback.sh
```
To delete enrolled prints:
```bash
fprintd-delete "$USER"
```

---

## License & Credits

Licensed under **LGPL-2.1-or-later** ([LICENSE](LICENSE)) matching `libfprint`.
- [`libfprint`](https://gitlab.freedesktop.org/libfprint/libfprint) & [`mincrmatt12/elan-spi-fingerprint`](https://github.com/mincrmatt12/elan-spi-fingerprint)
- [`goodix-fp-linux-dev/libfprint`](https://github.com/goodix-fp-linux-dev/libfprint) (SIGFM)
- [`ronnaldrangel/asus-vivobook-x1605za-fingerprint-linux`](https://github.com/ronnaldrangel/asus-vivobook-x1605za-fingerprint-linux) (`eFSA80SC` press-mode state machine)
- [`pesoiq/asus-expertbook-elan322d-fingerprint-linux`](https://github.com/pesoiq/asus-expertbook-elan322d-fingerprint-linux) (two-sample consensus concept)
