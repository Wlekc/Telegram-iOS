load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

swift_library(
    name = "FileWatcher",
    module_name = "WleGramFileWatcher",
    srcs = glob(["Sources/**/*.swift"]),
    visibility = ["//visibility:public"],
)

swift_test(
    name = "FileWatcherTests",
    srcs = glob(["Tests/**/*.swift"]),
    deps = [":FileWatcher"],
)
