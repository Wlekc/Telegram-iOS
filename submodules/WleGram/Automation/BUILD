load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

swift_library(
    name = "Automation",
    module_name = "WleGramAutomation",
    srcs = glob(["Sources/**/*.swift"]),
    visibility = ["//visibility:public"],
)

swift_test(
    name = "AutomationTests",
    srcs = glob(["Tests/**/*.swift"]),
    deps = [":Automation"],
)
