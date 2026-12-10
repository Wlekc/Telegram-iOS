load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

swift_library(
    name = "Processing",
    module_name = "VoiceStudioProcessing",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    linkopts = [
        "-framework", "CoreML",
        "-framework", "Accelerate",
        "-framework", "Foundation",
    ],
    deps = [
        "//submodules/VoiceStudio/AudioEngine:AudioEngine",
        "//submodules/VoiceStudio/AudioIO:AudioIO",
        "//submodules/VoiceStudio/CoreMLRuntime:CoreMLRuntime",
        "//submodules/VoiceStudio/VoiceProfiles:VoiceProfiles",
    ],
    visibility = [
        "//visibility:public",
    ],
)

# Host tests: the contract the whole feature lives on — that process() never returns failure, only
# either the processed audio or the original. The fake model and a failing converter exercise both
# paths without a device.
#   ./build-input/bazel-9.2.0-darwin-arm64 test //submodules/VoiceStudio/Processing:ProcessingTests
swift_test(
    name = "ProcessingTests",
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    deps = [
        ":Processing",
        "//submodules/VoiceStudio/AudioEngine:AudioEngine",
        "//submodules/VoiceStudio/AudioIO:AudioIO",
        "//submodules/VoiceStudio/VoiceProfiles:VoiceProfiles",
    ],
)
