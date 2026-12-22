# Third-party notices

## Folder notices

- [`engine/`](engine/NOTICE.md) — the imported and ported CHIMERA full-physics
  engine, phoneme data, body data, and head geometry. That notice is the
  self-contained attribution and licence record for this folder.

## Vendored projects

### FM-1 Chimera Vocal

- Source: <https://github.com/shan-sherif/fm-1-chimera-vocal>
- Revision: `482e18add3e94443bc18b3731ff6105518549543` (`v1.2.0`)
- Location: `vendor/fm-1-chimera-vocal`
- Licence: mixed, as recorded in `vendor/fm-1-chimera-vocal/LICENSE`; the PoC
  imports only the MIT-licensed material identified by `engine/NOTICE.md`.
  The MPL-2.0 firmware application and CMUdict data are not imported into the
  PoC engine or GUI.

### raylib

- Copyright: Ramon Santamaria and raylib contributors
- Source: <https://github.com/raysan5/raylib>
- Release and revision: 6.0,
  `dbc56a87da87d973a9c5baa4e7438a9d20121d28`
- Location: `vendor/raylib`
- Licence: zlib; see `vendor/raylib/LICENSE`.

### raygui

- Copyright: Ramon Santamaria and raygui contributors
- Source: <https://github.com/raysan5/raygui>
- Release and revision: 5.0,
  `020a61bebcbe288b4414de3416e219ef40af847a`
- Location: `vendor/raygui`
- Licence: zlib; see `vendor/raygui/LICENSE`.

## Reference projects

### Apple AudioUnitSDK

- Source: <https://github.com/apple/AudioUnitSDK>
- Licence: Apache-2.0.
- Use: reviewed as a reference for Audio Unit v2 component lifecycle and
  dispatch behavior. No AudioUnitSDK source is copied, vendored, or linked;
  the component shim is implemented against the macOS SDK headers.
