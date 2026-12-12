# WleGram

Custom client features live here, separately from Voice Studio and TelegramCore.

## Settings

`Settings` builds the `WleGramSettings` module. The default settings screen opens it through
`PeerInfoSettingsSection.wleGram`. Voice Studio remains accessible inside this screen; its
recording pipeline is unchanged. Keep dependencies downward: this module must not import
TelegramUI, which imports it.

Only working entry points belong on the screen. Do not add switches for unimplemented
network behavior. Ghost mode must use per-account preferences and cover both legacy and
Lean sync paths before exposing read suppression. Account presence is global, not per-chat;
chat exceptions cannot make the online status different for individual peers.

## Verification

Build and check the screen on macOS/iOS before claiming completion. Check Settings → WleGram
→ Voice Studio and back navigation, light/dark themes, and large text. Record the navigation
and inspect frames according to the root AGENTS.md. Linux source checks are not an iOS build.

Settings v2 uses a separate navigation path and does not yet expose this section.
