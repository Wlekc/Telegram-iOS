load("@build_bazel_rules_swift//swift:swift.bzl", "swift_library")

swift_library(
    name = "TelegramIntegration",
    module_name = "VoiceStudioTelegramIntegration",
    srcs = glob([
        "Sources/**/*.swift",
    ]),
    copts = [
        "-warnings-as-errors",
    ],
    linkopts = [
        "-framework", "UIKit",
        "-framework", "Foundation",
        "-framework", "UniformTypeIdentifiers",
    ],
    deps = [
        "//submodules/SSignalKit/SwiftSignalKit",
        "//submodules/AccountContext:AccountContext",
        "//submodules/ItemListUI",
        "//submodules/TelegramCore",
        "//submodules/TelegramPresentationData",
        "//submodules/PresentationDataUtils",
        "//submodules/Display",
        "//submodules/VoiceStudio/AudioEngine:AudioEngine",
        "//submodules/VoiceStudio/AudioIO:AudioIO",
        "//submodules/VoiceStudio/CoreMLRuntime:CoreMLRuntime",
        "//submodules/VoiceStudio/ModelManager:ModelManager",
        "//submodules/VoiceStudio/VoiceProfiles:VoiceProfiles",
        "//submodules/VoiceStudio/Processing:Processing",
        "//third-party/ZipArchive:ZipArchive",
    ],
    visibility = [
        "//visibility:public",
    ],
)
