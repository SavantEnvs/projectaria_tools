// libFuzzer harness over projectaria_tools' parsers of untrusted files.
// One source, one target per reader: build.sh compiles it once per -DFUZZ_<TARGET>.
// The MPS readers take a file path, so each input is written to a fresh mkstemps()
// file under $TMPDIR (fallback /tmp) and removed afterwards; nothing else is kept
// across inputs. Expected rejections (std::exception) are not findings.
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <string>
#include <unistd.h>

#include <SpeechDataProvider.h>
#include <calibration/loader/DeviceCalibrationJson.h>
#include <data_provider/json_io/FrontendTypesJson.h>
#include <mps/EyeGazeReader.h>
#include <mps/GlobalPointCloudReader.h>
#include <mps/HandTrackingReader.h>
#include <mps/OnlineCalibrationsReader.h>
#include <mps/PointObservationReader.h>
#include <mps/StaticCameraCalibrationReader.h>
#include <mps/TrajectoryReaders.h>

namespace mps = projectaria::tools::mps;

namespace {
std::string writeTemp(const uint8_t* data, size_t size, const char* suffix) {
  const char* dir = getenv("TMPDIR");
  std::string tmpl = std::string(dir && *dir ? dir : "/tmp") + "/aria_fuzz_XXXXXX" + suffix;
  int fd = mkstemps(tmpl.data(), static_cast<int>(strlen(suffix)));
  if (fd < 0) {
    abort();
  }
  size_t off = 0;
  while (off < size) {
    ssize_t n = write(fd, data + off, size - off);
    if (n <= 0) {
      abort();
    }
    off += static_cast<size_t>(n);
  }
  close(fd);
  return tmpl;
}

mps::StreamCompressionMode modeFor(const uint8_t* data, size_t size) {
  // gzip magic (RFC 1952): the readers' 1-arg overloads pick the mode from the file
  // extension; we pick it from the content instead so one target covers both.
  return (size >= 2 && data[0] == 0x1f && data[1] == 0x8b) ? mps::StreamCompressionMode::GZIP
                                                           : mps::StreamCompressionMode::NONE;
}
} // namespace

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
#if defined(FUZZ_CALIB_JSON)
  std::string s(reinterpret_cast<const char*>(data), size);
  try {
    auto calib = projectaria::tools::calibration::deviceCalibrationFromJson(s);
    if (calib) {
      for (const auto& label : calib->getAllLabels()) {
        (void)calib->getCameraCalib(label);
        (void)calib->getImuCalib(label);
      }
    }
  } catch (const std::exception&) {
  }
#elif defined(FUZZ_ONLINE_CALIB_STATE_JSON)
  std::string s(reinterpret_cast<const char*>(data), size);
  try {
    auto st = projectaria::tools::json::onlineCalibStateFromJsonStr(s);
    if (st) {
      (void)projectaria::tools::json::onlineCalibStateToJsonStr(*st);
    }
  } catch (const std::exception&) {
  }
#else
#if defined(FUZZ_MPS_ONLINE_CALIB)
  const char* suffix = ".jsonl";
#elif defined(FUZZ_AEA_SPEECH)
  const char* suffix = ".csv";
#else
  const char* suffix = ".csv";
#endif
  std::string path = writeTemp(data, size, suffix);
  try {
#if defined(FUZZ_MPS_EYE_GAZE)
    (void)mps::readEyeGaze(path);
#elif defined(FUZZ_MPS_HAND_TRACKING)
    (void)mps::readHandTrackingResults(path);
#elif defined(FUZZ_MPS_WRIST_PALM)
    (void)mps::readWristAndPalmPoses(path);
#elif defined(FUZZ_MPS_ONLINE_CALIB)
    (void)mps::readOnlineCalibration(path);
#elif defined(FUZZ_MPS_CLOSED_LOOP)
    (void)mps::readClosedLoopTrajectory(path);
#elif defined(FUZZ_MPS_OPEN_LOOP)
    (void)mps::readOpenLoopTrajectory(path);
#elif defined(FUZZ_MPS_GLOBAL_POINTS)
    (void)mps::readGlobalPointCloud(path, modeFor(data, size));
#elif defined(FUZZ_MPS_POINT_OBS)
    (void)mps::readPointObservations(path, modeFor(data, size));
#elif defined(FUZZ_MPS_STATIC_CALIB)
    (void)mps::readStaticCameraCalibrations(path);
#elif defined(FUZZ_AEA_SPEECH)
    // AEA speech.csv: the constructor parses every line and groups words into sentences;
    // the time queries then walk the sentence map (before / inside / between / after).
    namespace aea = projectaria::dataset::aea;
    using projectaria::tools::data_provider::TimeQueryOptions;
    aea::SpeechDataProvider speech(path);
    if (!speech.empty()) {
      for (int64_t t : {int64_t{0}, int64_t{129700000000}, int64_t{INT64_MAX}}) {
        for (auto opt : {TimeQueryOptions::Before, TimeQueryOptions::After, TimeQueryOptions::Closest}) {
          (void)speech.getSentenceDataByTimestampNs(t, opt);
          (void)speech.getWordDataByTimestampNs(t, opt);
        }
      }
    }
#else
#error "define one FUZZ_<TARGET>"
#endif
  } catch (const std::exception&) {
  }
  unlink(path.c_str());
#endif
  return 0;
}
