#!/usr/bin/env bash
# mayhem/build.sh — build projectaria_tools' MPS/calibration readers + fuzz harnesses + the MPS unit tests.
#
# Upstream's CMake build unconditionally fetches and builds VRS (with XPRS/FFmpeg), Ocean and
# dispenso even for the CSV/JSON readers. The readers' real link closure is small: core/mps,
# core/calibration (+ camera_projections, loader), core/data_provider/json_io and VRS's logging
# sources. build.sh compiles exactly those upstream sources (unmodified) against pinned, in-image
# dependency sources under /opt/toolchains/deps (see mayhem/Dockerfile), so it is air-gapped and
# re-runnable. The VRS data provider (which needs the full VRS+Ocean+FFmpeg stack) is not built.
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${AR:=ar}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"
D=/opt/toolchains/deps
INC=(-Icore -Icore/mps -Iprojects/AriaEverydayActivities/data_provider
     -I"$D/eigen-19cacd3/src" -I"$D/sophus-1.22.10/src"
     -I"$D/nlohmann-json-3.11.3/src/single_include"
     -I"$D/fast-cpp-csv-parser-574a9fe/include"
     -I"$D/vrs-e0ed743/src/vrs/oss" -I"$D/vrs-e0ed743/src")
# Same global definitions as upstream's top-level CMakeLists.txt / cmake/Setup3rdParty.cmake.
DEFS=(-DEIGEN_DONT_VECTORIZE -DEIGEN_DONT_ALIGN -DSOPHUS_DISABLE_ENSURES)

LIB_SRCS=(core/mps/*.cpp core/calibration/*.cpp
          core/calibration/camera_projections/CameraProjection.cpp
          core/calibration/loader/DeviceCalibrationJson.cpp
          core/calibration/loader/SensorCalibrationJson.cpp
          core/calibration/utility/Distort.cpp
          core/data_provider/json_io/FrontendTypesJson.cpp
          projects/AriaEverydayActivities/data_provider/SpeechDataProvider.cpp
          "$D/vrs-e0ed743/src/vrs/oss/logging/Log.cpp"
          "$D/vrs-e0ed743/src/vrs/oss/logging/Checks.cpp")
LIBS=(-lfmt -lboost_iostreams -lz -lpthread)

# compile_lib <outdir> <flags...>: compile LIB_SRCS (in parallel) into <outdir>/libaria.a
compile_lib() {
  local out="$1"; shift
  mkdir -p "$out/obj"
  rm -f "$out"/obj/*.o "$out/libaria.a"
  local s pids=() rc=0
  for s in "${LIB_SRCS[@]}"; do
    "$CXX" -std=c++20 "$@" "${DEFS[@]}" "${INC[@]}" -c "$s" -o "$out/obj/$(echo "$s" | tr / _).o" &
    pids+=($!)
    if [ "${#pids[@]}" -ge "$MAYHEM_JOBS" ]; then wait "${pids[0]}" || rc=1; pids=("${pids[@]:1}"); fi
  done
  for s in "${pids[@]}"; do wait "$s" || rc=1; done
  [ "$rc" -eq 0 ] || { echo "library compile failed" >&2; exit 1; }
  "$AR" rcs "$out/libaria.a" "$out"/obj/*.o
}

# 1) Sanitized + DWARF-3 build of the project sources, then each harness twice (fuzzer + standalone).
FZ=build/mayhem-fuzz
# Coverage feedback for libFuzzer on the project sources AND the harness (not only at link time).
SANCOV_FLAGS="-fsanitize=fuzzer-no-link"
# shellcheck disable=SC2086
compile_lib "$FZ" -O1 $SANCOV_FLAGS $SANITIZER_FLAGS $DEBUG_FLAGS
# shellcheck disable=SC2086
"$CXX" $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o "$FZ/lsan_off.o"
# shellcheck disable=SC2086
"$CC" $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o "$FZ/standalone_main.o"

TARGETS=(mps_eye_gaze mps_hand_tracking mps_wrist_palm mps_online_calib mps_closed_loop
         mps_open_loop mps_global_points mps_point_obs mps_static_calib
         calib_json online_calib_state_json aea_speech)
for t in "${TARGETS[@]}"; do
  def="-DFUZZ_$(echo "$t" | tr a-z A-Z)"
  # shellcheck disable=SC2086
  "$CXX" -std=c++20 -O1 $SANCOV_FLAGS $SANITIZER_FLAGS $DEBUG_FLAGS "$def" "${DEFS[@]}" "${INC[@]}" \
    -c mayhem/harnesses/fuzz_readers.cpp -o "$FZ/fuzz_$t.o"
  # shellcheck disable=SC2086
  "$CXX" $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE "$FZ/fuzz_$t.o" "$FZ/lsan_off.o" \
    "$FZ/libaria.a" "${LIBS[@]}" -o "/mayhem/fuzz_$t"
  # shellcheck disable=SC2086
  "$CXX" $SANCOV_FLAGS $SANITIZER_FLAGS $DEBUG_FLAGS "$FZ/fuzz_$t.o" "$FZ/standalone_main.o" "$FZ/lsan_off.o" \
    "$FZ/libaria.a" "${LIBS[@]}" -o "/mayhem/fuzz_$t-standalone"
done

# 2) Upstream's MPS unit tests (core/mps/test, GoogleTest) with NORMAL flags, for mayhem/test.sh.
TS=build/mayhem-test
# shellcheck disable=SC2086
compile_lib "$TS" -O1 $COVERAGE_FLAGS
mkdir -p build/mayhem-test/bin
rm -f build/mayhem-test/bin/mps_*
for f in core/mps/test/Test*.cpp; do
  n="mps_$(basename "$f" .cpp)"
  # shellcheck disable=SC2086
  "$CXX" -std=c++20 -O1 $COVERAGE_FLAGS "${DEFS[@]}" "${INC[@]}" \
    -DTEST_FOLDER="$SRC/data/gen1/" -DTEST_FOLDER_GEN2="$SRC/data/gen2/" \
    "$f" "$TS/libaria.a" -lgmock -lgtest_main -lgtest "${LIBS[@]}" -o "$TS/bin/$n" &
done
wait
for f in core/mps/test/Test*.cpp; do
  [ -x "$TS/bin/mps_$(basename "$f" .cpp)" ] || { echo "test build failed: $f" >&2; exit 1; }
done
echo "build.sh: done"
