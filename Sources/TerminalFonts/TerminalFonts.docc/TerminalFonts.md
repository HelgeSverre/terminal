# ``TerminalFonts``

Optional bundled monospace font families and Nerd Font symbols for
`TerminalUI`.

## Overview

`TerminalUI` renders out of the box with system Menlo without shipping font
binaries. Add `TerminalFonts` (~7.4 MB) to bundle and activate five monospace
families (`Obel Mono`, `JetBrains Mono`, `Fira Code`, `Hack`, and
`IBM Plex Mono`) alongside Symbols Nerd Font Mono for icon fallback.

When a file imports only `TerminalFonts`, call ``register()`` directly:

```swift
import TerminalFonts

TerminalFonts.register()
```

When a file imports both `TerminalUI` and `TerminalFonts`, qualify the function
import because `TerminalUI` declares a `TerminalFonts` enum that shadows this
module name:

```swift
import TerminalUI
import func TerminalFonts.register

register()
```

## Bundled Resources

- **SwiftPM (script-built `.app` bundles):** copy
  `Terminal_TerminalFonts.bundle` into `Contents/Resources/` (or copy `Fonts/`
  into `Contents/Resources/Fonts/` and assign `TerminalResources.bundle = .main`).
- **Prebuilt XCFrameworks:** `TerminalFonts.xcframework` carries `Fonts/` inside
  its framework `Resources/` directory automatically.

## Topics

### Registration & Bundle

- ``register()``
- ``bundle``

### Font Families

- ``defaultFamily``
- ``bundledFamilies``
- ``installedFamilies()``
