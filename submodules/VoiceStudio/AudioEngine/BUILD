load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

# Voice Studio's audio engine: the effect chain and the DSP behind it.
#
# Deliberately free of Telegram dependencies — it is a pure AVFoundation/Accelerate library, which
# is what lets its maths be pinned by host tests below (they need no simulator and no codesigning).
swift_library(
    name = "AudioEngine",
    module_name = "VoiceStudioAudioEngine",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    linkopts = [
        "-framework", "AVFoundation",
        "-framework", "Accelerate",
        "-framework", "Foundation",
    ],
    visibility = [
        "//visibility:public",
    ],
)

swift_library(
    name = "AudioEngineTestsLib",
    testonly = True,
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    deps = [
        ":AudioEngine",
    ],
)

# Host (macOS) tests: the filter designs and the compressor's gain curve are pure maths, so they
# run without a device.
#   ./build-input/bazel-9.2.0-darwin-arm64 test //submodules/VoiceStudio/AudioEngine:AudioEngineDSPTests
swift_test(
    name = "AudioEngineDSPTests",
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    deps = [
        ":AudioEngine",
    ],
)
