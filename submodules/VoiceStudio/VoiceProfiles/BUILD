load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

swift_library(
    name = "VoiceProfiles",
    module_name = "VoiceStudioVoiceProfiles",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    linkopts = [
        "-framework", "Foundation",
    ],
    deps = [
        "//submodules/SSignalKit/SwiftSignalKit",
        "//submodules/VoiceStudio/AudioEngine:AudioEngine",
    ],
    visibility = [
        "//visibility:public",
    ],
)

# Host tests: CRUD, the single-global-default rule, per-chat binding and the resolution order that
# decides whether a recording gets processed at all.
#   ./build-input/bazel-9.2.0-darwin-arm64 test //submodules/VoiceStudio/VoiceProfiles:VoiceProfilesTests
swift_test(
    name = "VoiceProfilesTests",
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    deps = [
        ":VoiceProfiles",
        "//submodules/VoiceStudio/AudioEngine:AudioEngine",
    ],
)
