load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# The codec bridge: Telegram's Opus/Ogg voice messages in and out.
#
# This is the one part of Voice Studio that must match Telegram's byte format exactly — a message
# it re-encodes has to be indistinguishable from one the stock recorder produced, or the receiver's
# client may refuse it. It therefore links the same `OpusBinding` the recorder uses rather than
# carrying its own Opus.
swift_library(
    name = "AudioIO",
    module_name = "VoiceStudioAudioIO",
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
        "//submodules/OpusBinding:OpusBinding",
        "//submodules/VoiceStudio/AudioEngine:AudioEngine",
    ],
    visibility = [
        "//visibility:public",
    ],
)
