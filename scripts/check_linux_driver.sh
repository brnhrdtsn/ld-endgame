#!/bin/sh
# Build artifacts stay out of the source tree. Set KDIR to a prepared kernel tree
# (plus ARCH / CROSS_COMPILE / KBUILD_EXTRA_SYMBOLS for ARM64 DE25 builds).
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)
build="$root/tmp/linux-driver-check"
rm -rf "$build"
mkdir -p "$build/kmod" "$build/native"

echo "=== 1. C driver ring/DMA state-machine UBSan tests ==="
for src in \
  test_rf_capture_ring.c \
  test_analog_dma.c \
  test_analog_timed_dma.c \
  test_audio_selected_dma.c \
  test_efm_timed_dma.c \
  test_core.c
do
  exe="$build/${src%.c}"
  cc -std=c11 -Wall -Wextra -Werror -fsanitize=undefined -g \
    -I "$root/hps/linux" "$root/hps/linux/$src" -o "$exe"
  "$exe"
done

echo "=== 2. Linux UAPI header compile checks ==="
for src in check_analog_uapi.c check_uapi.c; do
  cc -std=c11 -Wall -Wextra -Werror -c "$root/hps/linux/$src" -o "$build/${src%.c}.o"
done

echo "=== 3. Production C++ audio/DMA UBSan tests ==="
if command -v g++ >/dev/null 2>&1; then
  for src in \
    test_efm_recovering_audio.cpp \
    test_efm_recovery_timeline.cpp \
    test_efm_audio_first.cpp \
    test_efm_playback_budget.cpp \
    test_analog_dma_buffer.cpp \
    test_cx_expander.cpp \
    test_audio_live_telemetry.cpp
  do
    exe="$build/${src%.cpp}"
    g++ -std=c++20 -Wall -Wextra -Werror -fsanitize=undefined -g -pthread \
      -I "$root/host" -I "$root/hps" -I "$root/hps/linux" \
      "$root/host/$src" -o "$exe"
    "$exe"
  done
else
  echo "Skipping C++ UBSan tests: g++ not found."
fi

echo "=== 4. Native C shared libs (ethadc_packets.so, rf_live_pack.so, librf_std_detect.so) + Linux POSIX Python tests ==="
cc -O2 -Wall -Wextra -Werror -shared -fPIC "$root/hps/ethadc_packets.c" -o "$build/native/ethadc_packets.so"
cc -O2 -Wall -Wextra -Werror -shared -fPIC "$root/hps/rf_live_pack.c" -o "$build/native/rf_live_pack.so"
cc -std=c99 -O2 -Wall -Wextra -Werror -shared -fPIC "$root/hps/rf_standard_detect.c" -lm -o "$build/native/librf_std_detect.so"
if command -v python3 >/dev/null 2>&1; then
  # Copy Python modules alongside the built native .so libs out-of-tree so wire/vector tests run without skips.
  cp "$root/hps/"*.py "$build/native/"
  ENDGAME_NATIVE_DIR="$build/native" PYTHONPATH="$build/native:$root/host:$root" python3 -m unittest \
    test_rf_ethadc \
    test_rf_live_pack_vectors \
    hps.test_adc_video_probe \
    hps.test_audio_playback_owner \
    hps.test_audio_selection \
    hps.test_audio_web \
    hps.test_rf_eq_solver \
    hps.test_rf_standard_detect \
    hps.test_vbi_decoder \
    hps.test_cea608_decoder \
    hps.test_disc_health \
    hps.test_rf_packed_network \
    hps.test_rf_snapshot \
    hps.test_rf_source_owner \
    hps.test_rf_stream_dma \
    hps.test_rf_stream_uio \
    hps.test_rf_uio \
    -v
fi

echo "=== 5. Out-of-tree kernel module builds (W=1 -Werror) ==="
if [ -n "${KDIR:-}" ]; then
  cp \
    "$root/hps/linux/endgame_rf_capture.c" \
    "$root/hps/linux/rf_capture_ring.h" \
    "$root/hps/linux/rf_capture_uapi.h" \
    "$root/hps/linux/endgame_rf_dma.c" \
    "$root/hps/linux/endgame_audio_return.c" \
    "$root/hps/linux/endgame_analog_dma.c" \
    "$root/hps/linux/analog_dma_core.h" \
    "$root/hps/linux/analog_dma_uapi.h" \
    "$root/hps/linux/endgame_dma.c" \
    "$root/hps/linux/endgame_core.h" \
    "$root/hps/linux/endgame_uapi.h" \
    "$root/hps/linux/Makefile" \
    "$build/kmod/"
  extra_sym="${KBUILD_EXTRA_SYMBOLS:-}"
  make -C "$KDIR" M="$build/kmod" \
    ${ARCH:+ARCH="$ARCH"} \
    ${CROSS_COMPILE:+CROSS_COMPILE="$CROSS_COMPILE"} \
    ${extra_sym:+KBUILD_EXTRA_SYMBOLS="$extra_sym"} \
    W=1 modules
else
  echo 'Kernel module build not run: set KDIR to a prepared kernel header/build tree.'
fi
