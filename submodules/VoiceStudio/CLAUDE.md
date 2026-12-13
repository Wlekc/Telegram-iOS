# VoiceStudio — agent notes

Voice Studio processes a recorded voice message on the device before it is sent: a simple
pitch/formant/volume effect and, when imported, an ONNX voice-conversion model. Nothing leaves
the iPhone, and there is no cloud inference anywhere in it. Core ML is deliberately not used:
models arrive as `.onnx` (plus an optional retrieval `.index`) and run through ONNX Runtime.

## The architecture decision, and why it is not a DYLIB

The module is a set of **static Swift libraries compiled into the app binary**, linked through
Bazel exactly like every other `submodules/*` library. It is deliberately **not** a dynamic
framework dropped into the IPA:

- A non-jailbroken iPhone kills a binary whose `LC_LOAD_DYLIB` points at a framework the app was
  not signed against. iOS library validation and AMFI reject the load at launch; there is no
  supported way to add a `.dylib` to a signed IPA and have it load. Anything that claims otherwise
  is a code-signing bypass, which is out of scope.
- Compiling in is the mechanism the tree already uses for everything else, so it needs no new
  signing, no new `clients` entry in `framework_exported_symbols` (the module is inside
  `TelegramUIFramework`, not a new client of it), and no IPA repacking step.

**The graph:**

```
submodules/VoiceStudio/AudioEngine          pure DSP, no Telegram deps
submodules/VoiceStudio/AudioIO              Opus/Ogg in and out (uses the recorder's own OpusBinding)
submodules/VoiceStudio/ModelManager         import / delete for .onnx + .index in Application Support
submodules/VoiceStudio/VoiceProfiles        profiles (pitch/formant/volume), per-chat binding, resolution
submodules/VoiceStudio/OnnxRuntime          ONNX session wrapper over the vendored xcframework (load per use, unload after)
submodules/VoiceStudio/Processing           the pipeline: decode → effect/model → encode (never fails)
submodules/VoiceStudio/TelegramIntegration  the coordinator + the settings screen
```

Dependencies point downward only. `TelegramUI` depends on `TelegramIntegration`; nothing in
`VoiceStudio/*` depends on `TelegramUI`, which would be a cycle Bazel rejects.

## The contract that makes the feature safe

`VoiceMessageProcessor.process` **never returns a failure**. It returns either the processed audio
or the original bytes it was given. That is what makes "a processing error must not stop the
original being sent" structurally true rather than a rule every call site has to remember, and it
is why `ChatControllerMediaRecording` can call it unconditionally.

`ProcessingTests` pins it on the decode-failure and no-profile paths. If you add a failure mode,
add a test for it here — a failure that throws instead of returning the original is a bug that
loses a user's recording.

## Where the pipeline is wired

`ChatControllerMediaRecording.dismissMediaRecorder`, in the `.preview` and `.send` branches, calls
`processVoiceRecording` before the bytes are stored in the MediaBox. That is the point where the
original is still in hand and the `duration` / `waveform` metadata that goes with it is recomputed
from the processed file when processing changed it.

The settings row is `PeerInfoSettingsSection.voiceStudio`: one case in `PeerInfoScreen.swift`, one
row in `PeerInfoSettingsItems.swift` (section `.advanced`, id `7`), one `case` in
`PeerInfoScreenSettingsActions.swift`, one key `Settings.VoiceStudio` in
`Telegram/Telegram-iOS/en.lproj/Localizable.strings`, and the `PresentationResourcesSettings.voiceStudio` icon.

## What is deliberately not implemented

- **REAL-TIME mode.** Processing is offline only, performed on the finished recording before
  it is sent. The settings screen therefore does not offer a realtime mode. Per the spec it must
  not be presented as working until it is.
- **The "send the original instead" toggle in the recording preview.** The processed recording is
  what the preview and the send use; the original bytes are kept by the processor but there is no
  UI yet to swap to them after the fact.
- **PTH / RVC weights.** Those are PyTorch weights and ONNX Runtime cannot execute them. A model
  in that format needs converting first: the `Wlekc/-` repository runs
  `.github/workflows/convert.yml` (dispatched through its Telegram bot) to produce an `.onnx`
  that can be imported; the manager rejects other formats as unsupported rather than pretending
  otherwise.
- **Synthesizer-only graphs** (the standard RVC `export_onnx` output: inputs
  `phone, phone_lengths, pitch, pitchf, ds, rnd`) are detected by
  `VoiceGraphFormat` (Processing module) from the declared inputs and run
  through the in-app chain: resample to 16 kHz, shared HuBERT basic model
  (Voice Studio → Basic Models, stored once by `ModelManager` as
  `BasicModelKind.hubert`), autocorrelation F0 tracker (`F0Tracker` in
  AudioEngine; RMVPE replaces it later), RVC mel-scale pitch conversion, and
  the synthesizer run with sessions loaded one at a time. A graph without
  `pitch`/`pitchf` is refused as pitch-less; failures surface in-app via
  `RVCOnnxConverter.lastFailureReason` and send the original.

## Testing

The DSP, the codec round-trip, the model gates, the profile resolution and the processor contract
are all host tests (`swift_test`), which run on macOS without a device:

```
./build-input/bazel-9.2.0-darwin-arm64 test //submodules/VoiceStudio/Processing:ProcessingTests
```

The `AudioEngineDSPTests` pin pitch (semitones, duration-preserving), formant and volume on short
synthetic tones; `ProcessingTests` pins the fallback contract. Inference equivalence against
PyTorch is not tested here — that check belongs to the device pass with a real converted model.
