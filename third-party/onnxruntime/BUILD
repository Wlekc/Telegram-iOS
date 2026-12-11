load("@build_bazel_rules_apple//apple:apple.bzl", "apple_static_xcframework_import")

# ONNX Runtime 1.21.0 for iOS (arm64 device slice only), vendored from Microsoft's official
# NuGet package `Microsoft.ML.OnnxRuntime` 1.21.0
# (runtimes/ios/native/onnxruntime.xcframework.zip inside the .nupkg,
# sha256 359b4782cfa2e288e6c4bbb9da1c231b085fb8e0d149faf8c3c843f54576559b).
#
# The usual download host (download.onnxruntime.ai, used by the CocoaPods pod) serves a
# certificate whose SAN does not match its hostname, so Bazel cannot fetch it; vendoring the
# identical xcframework — trimmed to the device slice this app builds for — is deterministic
# and offline. Simulator/Mac Catalyst slices were dropped to keep the vendored tree at 35 MB;
# host tests deliberately do not link this library (see //submodules/VoiceStudio/RVCOnnx).
apple_static_xcframework_import(
    name = "onnxruntime",
    xcframework_imports = glob(["onnxruntime.xcframework/**"]),
    visibility = ["//visibility:public"],
)
