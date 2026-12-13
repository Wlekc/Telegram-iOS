load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

swift_library(
    name = "Logging",
    module_name = "WleGramLogging",
    srcs = glob(["Sources/**/*.swift"]),
    visibility = ["//visibility:public"],
)

swift_test(
    name = "LoggingTests",
    srcs = glob(["Tests/**/*.swift"]),
    deps = [":Logging"],
)
