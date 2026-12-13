load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# The ONNX character-voice conversion, kept out of Processing so the macOS host tests never
# link the iOS ONNX Runtime xcframework. TelegramIntegration injects `RVCOnnxConverter.convert`
# into the processor; without that injection a character request fails soft to the original.
swift_library(
    name = "RVCOnnx",
    module_name = "VoiceStudioRVCOnnx",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    linkopts = [
        "-framework", "Accelerate",
        "-framework", "Foundation",
    ],
    deps = [
        "//submodules/VoiceStudio/AudioEngine:AudioEngine",
        "//submodules/VoiceStudio/OnnxRuntime:OnnxRuntime",
        "//submodules/VoiceStudio/Processing:Processing",
    ],
    visibility = [
        "//visibility:public",
    ],
)
