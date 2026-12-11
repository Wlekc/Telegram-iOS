load("@rules_cc//cc:objc_library.bzl", "objc_library")
load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

# The C++ ONNX Runtime session wrapper: one .mm over the C++ API in the vendored xcframework,
# exposing plain C functions Swift can call without knowing C++. The session is created per
# conversion and destroyed immediately after — no model stays resident between recordings.
objc_library(
    name = "OnnxRuntimeWrapper",
    module_name = "VoiceStudioOnnxRuntimeWrapper",
    enable_modules = True,
    hdrs = [
        "Sources/Public/VSOnnxRuntime.h",
    ],
    includes = [
        "Sources/Public",
    ],
    srcs = [
        "Sources/VSOnnxRuntime.mm",
    ],
    copts = [
        "-std=c++17",
    ],
    deps = [
        "//third-party/onnxruntime:onnxruntime",
    ],
    sdk_frameworks = [
        "Foundation",
    ],
    visibility = ["//visibility:public"],
)

swift_library(
    name = "OnnxRuntime",
    module_name = "VoiceStudioOnnxRuntime",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    linkopts = [
        "-lc++",
    ],
    deps = [
        ":OnnxRuntimeWrapper",
    ],
    visibility = [
        "//visibility:public",
    ],
)
