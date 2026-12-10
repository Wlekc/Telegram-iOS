load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

swift_library(
    name = "ModelManager",
    module_name = "VoiceStudioModelManager",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    linkopts = [
        "-framework", "CoreML",
        "-framework", "Foundation",
    ],
    deps = [
        "//submodules/SSignalKit/SwiftSignalKit",
        "//submodules/VoiceStudio/CoreMLRuntime:CoreMLRuntime",
    ],
    visibility = [
        "//visibility:public",
    ],
)

# Host tests: the SHA-256 implementation, the index round-trip, the size and licence gates, and the
# "a model is inert until accepted" rule are all pure logic and need no device.
#   ./build-input/bazel-9.2.0-darwin-arm64 test //submodules/VoiceStudio/ModelManager:ModelManagerTests
swift_test(
    name = "ModelManagerTests",
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    deps = [
        ":ModelManager",
        "//submodules/SSignalKit/SwiftSignalKit",
    ],
)
