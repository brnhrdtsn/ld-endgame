#!/bin/sh
# Turnkey installer for ld-endgame on Terasic DE25-Nano Rev B (Ubuntu 22.04.3 ARM64, kernel 6.12.11).
# Run from the extracted ld-endgame-*-de25-sd-bundle directory:
#   sudo ./install.sh
#
# Options:
#   --verify-only           Verify bundle SHA-256 checksums and exit without modifying disk
#   --skip-boot-scr         Update FPGA fabric, runtime, and services without touching /dev/mmcblk0p1
#   --offline               Do not run apt-get to install missing Ubuntu runtime packages
#   --enable-https          Generate a fresh per-device self-signed TLS certificate in /etc/ld-endgame/
#   --hostname <name>       Set system hostname (e.g. ldendgame)
#   --boot-dev <dev>        FAT boot partition device (default: /dev/mmcblk0p1)
#   --allow-kernel-mismatch Skip the exact 6.12.11-gd7d192a9ddd9 kernel version check
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
EXPECTED_KERNEL="6.12.11-gd7d192a9ddd9"
BOOT_DEV="/dev/mmcblk0p1"
VERIFY_ONLY=0
SKIP_BOOT_SCR=0
OFFLINE=0
ENABLE_HTTPS=0
ALLOW_KERNEL_MISMATCH=0
SET_HOSTNAME=""

while [ $# -gt 0 ]; do
    case "$1" in
        --verify-only) VERIFY_ONLY=1 ;;
        --skip-boot-scr) SKIP_BOOT_SCR=1 ;;
        --offline) OFFLINE=1 ;;
        --enable-https) ENABLE_HTTPS=1 ;;
        --allow-kernel-mismatch) ALLOW_KERNEL_MISMATCH=1 ;;
        --hostname)
            shift
            [ $# -gt 0 ] || { echo "ERROR: --hostname requires a value" >&2; exit 2; }
            SET_HOSTNAME="$1"
            ;;
        --boot-dev)
            shift
            [ $# -gt 0 ] || { echo "ERROR: --boot-dev requires a device path" >&2; exit 2; }
            BOOT_DEV="$1"
            ;;
        -h|--help)
            sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1" >&2
            exit 2
            ;;
    esac
    shift
done

cd "$SCRIPT_DIR"

echo "=== 1. Verifying release bundle SHA-256 checksums ==="
sha256sum -c SHA256SUMS
if [ "$VERIFY_ONLY" -eq 1 ]; then
    echo "BUNDLE_VERIFIED"
    exit 0
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: install.sh must be run as root (use: sudo ./install.sh)" >&2
    exit 1
fi

ARCH=$(uname -m)
if [ "$ARCH" != "aarch64" ]; then
    echo "ERROR: Expected aarch64 DE25-Nano host, got $ARCH" >&2
    exit 1
fi

KERNEL=$(uname -r)
if [ "$ALLOW_KERNEL_MISMATCH" -ne 1 ] && [ "$KERNEL" != "$EXPECTED_KERNEL" ]; then
    echo "ERROR: Expected Terasic DE25-Nano kernel $EXPECTED_KERNEL, got $KERNEL" >&2
    echo "       Use the official Terasic DE25-Nano Ubuntu 22.04.3 SD image, or rebuild .ko modules for your kernel." >&2
    exit 1
fi

echo "=== 2. Checking Ubuntu ARM64 runtime dependencies ==="
MISSING_PKGS=""
if ! ldconfig -p 2>/dev/null | grep -q 'libQt6Core\.so\.6'; then
    MISSING_PKGS="$MISSING_PKGS libqt6core6"
fi
if ! ldconfig -p 2>/dev/null | grep -q 'libsamplerate\.so\.0'; then
    MISSING_PKGS="$MISSING_PKGS libsamplerate0"
fi
if ! command -v ethtool >/dev/null 2>&1; then
    MISSING_PKGS="$MISSING_PKGS ethtool"
fi
if [ "$ENABLE_HTTPS" -eq 1 ] && ! python3 -c "import cryptography" >/dev/null 2>&1; then
    MISSING_PKGS="$MISSING_PKGS python3-cryptography"
fi

if [ -n "$MISSING_PKGS" ]; then
    if [ "$OFFLINE" -eq 1 ]; then
        echo "ERROR: Missing required packages (offline mode):$MISSING_PKGS" >&2
        echo "       Install manually with: sudo apt-get install -y$MISSING_PKGS" >&2
        exit 1
    fi
    echo "Installing missing Ubuntu packages:$MISSING_PKGS"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $MISSING_PKGS
fi

echo "=== 3. Stopping active ld-endgame userspace services (if upgrading) ==="
for svc in endgame-ethadc.service endgame-adc.service endgame-web.service; do
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
        systemctl stop "$svc"
    fi
done

echo "=== 4. Installing FPGA fabric and Linux FPGA Manager loader ==="
FW_DIR="/lib/firmware/endgame-linux-trial-v1"
mkdir -p "$FW_DIR"
rm -rf "$FW_DIR/personas" /var/lib/ld-endgame/persona /run/endgame-persona
if [ -d firmware/cores ]; then
    mkdir -p "$FW_DIR/cores"
    for old_rbf in "$FW_DIR"/cores/*.core.rbf; do
        [ -f "$old_rbf" ] || continue
        base=$(basename "$old_rbf")
        if [ ! -f "firmware/cores/$base" ]; then
            rm -f "$old_rbf"
        fi
    done
    for rbf in firmware/cores/*.core.rbf; do
        [ -f "$rbf" ] || continue
        base=$(basename "$rbf")
        install -m 644 "$rbf" "$FW_DIR/cores/${base}.new"
        mv -f "$FW_DIR/cores/${base}.new" "$FW_DIR/cores/${base}"
    done
    rm -f "$FW_DIR/playback.core.rbf"
    if [ -f "$FW_DIR/cores/ntsc.core.rbf" ]; then
        ln -sfn "cores/ntsc.core.rbf" "$FW_DIR/playback.core.rbf.new"
        mv -f "$FW_DIR/playback.core.rbf.new" "$FW_DIR/playback.core.rbf"
    else
        install -m 644 firmware/playback.core.rbf "$FW_DIR/playback.core.rbf.new"
        mv -f "$FW_DIR/playback.core.rbf.new" "$FW_DIR/playback.core.rbf"
    fi
    (cd "$FW_DIR" && sha256sum cores/*.core.rbf > SHA256SUMS)
else
    rm -rf "$FW_DIR/cores"
    rm -f "$FW_DIR/playback.core.rbf"
    install -m 644 firmware/playback.core.rbf "$FW_DIR/playback.core.rbf.new"
    mv -f "$FW_DIR/playback.core.rbf.new" "$FW_DIR/playback.core.rbf"
    (cd "$FW_DIR" && sha256sum playback.core.rbf > SHA256SUMS)
fi
install -m 644 firmware/playback.dtbo "$FW_DIR/playback.dtbo"
install -m 755 scripts/load.sh "$FW_DIR/load.sh"

echo "=== 5. Installing runtime bundle, ETHADC sender, and boot scripts ==="
BOOT_DIR="/opt/endgame-boot"
STATE_DIR="/var/lib/ld-endgame"
mkdir -p "$BOOT_DIR/ethadc" "$STATE_DIR"
install -m 755 scripts/prepare.sh scripts/web.sh scripts/bind-rf.sh scripts/switch-core.sh "$BOOT_DIR/"
install -m 644 runtime/runtime.tar.gz "$BOOT_DIR/runtime.tar.gz.new"
mv -f "$BOOT_DIR/runtime.tar.gz.new" "$BOOT_DIR/runtime.tar.gz"
(cd "$BOOT_DIR" && sha256sum runtime.tar.gz > runtime.sha256)
install -m 644 runtime/rf-capture.sha256 "$BOOT_DIR/rf-capture.sha256"
cp -f ethadc/*.py "$BOOT_DIR/ethadc/"
install -m 755 ethadc/rf_live_pack.so ethadc/ethadc_packets.so "$BOOT_DIR/ethadc/"

echo "=== 6. Installing systemd services ==="
install -m 644 systemd/endgame-fabric-trial.service /etc/systemd/system/
install -m 644 systemd/endgame-runtime.service /etc/systemd/system/
install -m 644 systemd/endgame-web.service /etc/systemd/system/
install -m 644 systemd/endgame-adc.service /etc/systemd/system/
install -m 644 systemd/endgame-ethadc.service /etc/systemd/system/
# Remove obsolete drop-ins from older layouts if present.
rm -f /etc/systemd/system/endgame-runtime.service.d/digital-audio.conf \
      /etc/systemd/system/endgame-ethadc.service.d/cubic-policy.conf
rmdir /etc/systemd/system/endgame-runtime.service.d 2>/dev/null || true
rmdir /etc/systemd/system/endgame-ethadc.service.d 2>/dev/null || true
systemctl daemon-reload
systemctl enable endgame-ethadc.service >/dev/null 2>&1 || true

echo "=== 7. Seeding persistent configuration (preserving existing settings) ==="
if [ ! -f "$STATE_DIR/settings.json" ]; then
    cat > "$STATE_DIR/settings.json" <<'JSON'
{"version": 1, "preference": "auto", "resampler": "best", "analog_resampler": "best", "ac3_output": "stereo", "dts_output": "stereo", "analog_cx": "auto", "dnr_y": 1, "dnr_c": 2, "dehalo": 3, "cti": 2, "doc_mode": 1, "rf_mtf": 0, "ire0": 0, "rf_eq": "auto", "fm_wb": 1, "rfsic": 1, "yc_align": 1, "asym_iq": 1, "cfl": 1, "b5_wiener": 1, "osd": false}
JSON
fi
if [ ! -f "$STATE_DIR/session-seed" ]; then
    echo "1000" > "$STATE_DIR/session-seed"
fi
if [ ! -f "$STATE_DIR/ethadc.env" ]; then
    cat > "$STATE_DIR/ethadc.env" <<'ENV'
ETHADC_ENABLED=0
ETHADC_RECEIVER=
ENV
fi

if [ -n "$SET_HOSTNAME" ]; then
    echo "=== Setting hostname to $SET_HOSTNAME ==="
    hostnamectl set-hostname "$SET_HOSTNAME" || echo "$SET_HOSTNAME" > /etc/hostname
fi

if [ "$ENABLE_HTTPS" -eq 1 ]; then
    if [ ! -f /etc/ld-endgame/dashboard.crt ] || [ ! -f /etc/ld-endgame/dashboard.key ]; then
        echo "=== Generating per-device HTTPS certificate ==="
        mkdir -p /etc/ld-endgame
        chmod 700 /etc/ld-endgame
        rm -f /etc/ld-endgame/dashboard.crt /etc/ld-endgame/dashboard.key
        python3 scripts/certificate.py
    else
        echo "Existing /etc/ld-endgame/dashboard.crt and dashboard.key preserved."
    fi
fi

if [ "$SKIP_BOOT_SCR" -eq 0 ]; then
    echo "=== 8. Installing U-Boot script (boot.scr.uimg) to $BOOT_DEV ==="
    FAT_MNT=$(mktemp -d /run/ld-endgame-fat.XXXXXX)
    mount "$BOOT_DEV" "$FAT_MNT"
    trap 'umount "$FAT_MNT" 2>/dev/null || true; rmdir "$FAT_MNT" 2>/dev/null || true' EXIT
    if [ -f "$FAT_MNT/boot.scr.uimg" ] && [ ! -f "$FAT_MNT/boot-factory.scr.uimg" ]; then
        cp -p "$FAT_MNT/boot.scr.uimg" "$FAT_MNT/boot-factory.scr.uimg"
        cmp "$FAT_MNT/boot.scr.uimg" "$FAT_MNT/boot-factory.scr.uimg"
        echo "Backed up stock boot.scr.uimg -> boot-factory.scr.uimg"
    fi
    cp boot/boot.scr.uimg "$FAT_MNT/boot.scr.uimg.new"
    cmp boot/boot.scr.uimg "$FAT_MNT/boot.scr.uimg.new"
    sync
    mv -f "$FAT_MNT/boot.scr.uimg.new" "$FAT_MNT/boot.scr.uimg"
    sync
    cmp boot/boot.scr.uimg "$FAT_MNT/boot.scr.uimg"
    umount "$FAT_MNT"
    rmdir "$FAT_MNT"
    trap - EXIT
else
    echo "=== 8. Skipping /dev/mmcblk0p1 boot.scr.uimg update (--skip-boot-scr) ==="
fi

sync
echo ""
echo "================================================================"
echo "ld-endgame installation complete!"
echo "Next steps:"
echo "  1. Ensure QSPI flash is programmed with ld-endgame-*-de25-qspi.jic"
echo "     (only needed once per board or if HPS IO hash changes)."
echo "  2. Shut down cleanly:  sudo systemctl poweroff"
echo "  3. Set SW5 for standalone QSPI boot (MSEL=001 AS Fast):"
echo "       SW5.1 = OFF,  SW5.2 = ON,  SW5.3 = ON"
echo "  4. Power cycle the DE25-Nano. HDMI will display 'ld-endgame'"
echo "     and your board's web dashboard IPv4:8080 once ready."
echo "================================================================"
