# ``TerminalFonts``

Optional bundled monospace font families and Nerd Font symbols for
`TerminalUI`.

## Overview

`TerminalUI` renders out of the box with system Menlo without shipping font
binaries. Add `TerminalFonts` (~7.4 MB) to bundle and activate five monospace
families (`Obel Mono`, `JetBrains Mono`, `Fira Code`, `Hack`, and
`IBM Plex Mono`) alongside Symbols Nerd Font Mono for icon fallback.

Call ``TerminalFontPack/register()`` at launch:

```swift
import TerminalFonts
import TerminalUI

TerminalFontPack.register()
```

``TerminalFontPack`` avoids colliding with `TerminalUI.TerminalFonts` when both
modules are imported in the same file. Top-level ``register()``, ``bundle``,
``defaultFamily``, ``bundledFamilies``, and ``installedFamilies()`` remain
available for callers that import `TerminalFonts` alone or qualify
`import func TerminalFonts.register`.

## Bundled Resources

- **SwiftPM (script-built `.app` bundles):** copy
  `Terminal_TerminalFonts.bundle` into `Contents/Resources/`, or copy `Fonts/`
  into `Contents/Resources/Fonts/` and assign `TerminalResources.bundle = .main`.
- **Prebuilt XCFrameworks:** `TerminalFonts.xcframework` carries `Fonts/` inside
  its framework `Resources/` directory automatically.

## Topics

### Non-Colliding Entry Point

- ``TerminalFontPack``

### Top-Level Registration & Bundle

- ``register()``
- ``bundle``

### Top-Level Font Families

- ``defaultFamily``
- ``bundledFamilies``
- ``installedFamilies()``
