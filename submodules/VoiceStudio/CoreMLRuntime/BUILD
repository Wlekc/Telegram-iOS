load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

# Core ML inference for voice conversion.
#
# Links the system CoreML framework only — there is no third-party inference code here, because
# running a model means handing it to the system runtime, not shipping an interpreter.
swift_library(
    name = "CoreMLRuntime",
    module_name = "VoiceStudioCoreMLRuntime",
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
    visibility = [
        "//visibility:public",
    ],
)

swift_library(
    name = "CoreMLRuntimeTestsLib",
    testonly = True,
    srcs = glob([
        "Tests/**/*.swift",
    ]),
    deps = [
        ":CoreMLRuntime",
    ],
)
