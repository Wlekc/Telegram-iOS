load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

swift_library(
    name = "Plugins",
    module_name = "WleGramPlugins",
    srcs = glob(["Sources/**/*.swift"]),
    visibility = ["//visibility:public"],
)

swift_test(
    name = "PluginsTests",
    srcs = glob(["Tests/**/*.swift"]),
    deps = [":Plugins"],
)
