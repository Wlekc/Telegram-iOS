load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library", "swift_test")

swift_library(
    name = "DeletedMessages",
    module_name = "WleGramDeletedMessages",
    srcs = glob(["Sources/**/*.swift"]),
    visibility = ["//visibility:public"],
)

swift_test(
    name = "DeletedMessagesTests",
    srcs = glob(["Tests/**/*.swift"]),
    deps = [":DeletedMessages"],
)
