# VoiceStudio — agent notes

Voice Studio processes a recorded voice message on the device before it is sent: effects, noise
reduction, gain, and optionally a Core ML voice-conversion model. Nothing leaves the iPhone, and
there is no cloud inference anywhere in it.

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
submodules/VoiceStudio/CoreMLRuntime        Core ML load + inference
submodules/VoiceStudio/ModelManager         import / download / licence / delete / cache
submodules/VoiceStudio/VoiceProfiles        profiles, per-chat binding, resolution
submodules/VoiceStudio/Processing           the pipeline: decode → model → chain → encode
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
from the processed file when processing changed it (silence removal, speed).

The settings row is `PeerInfoSettingsSection.voiceStudio`: one case in `PeerInfoScreen.swift`, one
row in `PeerInfoSettingsItems.swift` (section `.advanced`, id `7`), one `case` in
`PeerInfoScreenSettingsActions.swift`, one key `Settings.VoiceStudio` in
`Telegram/Telegram-iOS/en.lproj/Localizable.strings`, and the `PresentationResourcesSettings.voiceStudio` icon.

## What is deliberately not implemented

- **REAL-TIME mode.** `AudioEngine.canRun(mode: .realtime, ...)` returns `false` unless every
  effect in the chain reports realtime support and any model does too — and no model does
  (`VoiceConversionAdapter.supportsRealtime` is `false`). The settings screen therefore does not
  offer it. Per the spec it must not be presented as working until it is.
- **The "send the original instead" toggle in the recording preview.** The processed recording is
  what the preview and the send use; the original bytes are kept by the processor but there is no
  UI yet to swap to them after the fact.
- **PTH / RVC models.** Those are PyTorch weights, not Core ML, and Core ML cannot execute them. A
  model in that format needs a separate conversion step before it can be imported; the manager
  rejects it as an unsupported format rather than pretending otherwise.

## Testing

The DSP, the codec round-trip, the model gates, the profile resolution and the processor contract
are all host tests (`swift_test`), which run on the CI macOS runner without a device:

```
./build-input/bazel-9.2.0-darwin-arm64 test //submodules/VoiceStudio/Processing:ProcessingTests
```

The `AudioEngineDSPTests` pin the filter maths and the compressor curve; `ProcessingTests` pins the
fallback contract. There is no device-only behaviour in the module — the Core ML path is exercised
through the protocol seam, so the tests do not need a Neural Engine.
