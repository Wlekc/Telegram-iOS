load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "Settings",
    module_name = "WleGramSettings",
    srcs = glob(["Sources/**/*.swift"]),
    copts = ["-warnings-as-errors"],
    linkopts = [
        "-framework", "UIKit",
        "-framework", "UniformTypeIdentifiers",
    ],
    deps = [
        "//submodules/AccountContext:AccountContext",
        "//submodules/Display",
        "//submodules/ItemListUI",
        "//submodules/PresentationDataUtils",
        "//submodules/SSignalKit/SwiftSignalKit",
        "//submodules/TelegramCore",
        "//submodules/TelegramPresentationData",
        "//submodules/VoiceStudio/TelegramIntegration:TelegramIntegration",
        "//submodules/WleGram/DeletedMessages:DeletedMessages",
        "//submodules/WleGram/Plugins:Plugins",
    ],
    visibility = ["//visibility:public"],
)
