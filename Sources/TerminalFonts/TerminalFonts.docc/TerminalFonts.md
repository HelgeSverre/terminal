# ``TerminalFonts``

Optional bundled monospace font families and Nerd Font symbols for
``TerminalUI``.

## Overview

`TerminalUI` renders out of the box with system Menlo without shipping font
binaries. Depend on `TerminalFonts` and call ``register()`` at launch to bundle
and activate five monospace families (`Obel Mono`, `JetBrains Mono`, `Fira Code`,
`Hack`, and `IBM Plex Mono`) alongside Symbols Nerd Font Mono for icon fallback.

```swift
import TerminalFonts

TerminalFonts.register()
```

## Topics

### Registration & Bundle

- ``register()``
- ``bundle``

### Font Families

- ``defaultFamily``
- ``bundledFamilies``
- ``installedFamilies()``
