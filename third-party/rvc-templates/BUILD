# RVC v2 generator template graphs (SynthesizerTrnMsNSFsidM, 32k/40k/48k) with external-data
# manifests. The graphs carry no usable weights: the app streams the user's own .pth weights
# into a weights.bin at the manifest offsets (see VoiceStudio's PthConverter), producing a
# runnable model.onnx + weights.bin pair per voice.
#
# Provenance: exported with Celestia's tools/export_templates.py from the RVC WebUI
# models_onnx.py (MIT), extracted from the Celestia 1.5.3 release APK assets
# (https://github.com/RonovaMain/Celestia). Template weights in the graphs are placeholders
# and are always replaced by the imported checkpoint's tensors at conversion time.
filegroup(
    name = "templates",
    srcs = [
        "v2_32k.json",
        "v2_32k.onnx",
        "v2_40k.json",
        "v2_40k.onnx",
        "v2_48k.json",
        "v2_48k.onnx",
    ],
    visibility = ["//visibility:public"],
)
