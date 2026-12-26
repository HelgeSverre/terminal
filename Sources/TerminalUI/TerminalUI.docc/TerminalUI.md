# ``TerminalUI``

Metal-rendered terminal views for AppKit, UIKit, and SwiftUI with keyboard and
IME input, pointer selection, hyperlinks, find bar integration, clipboard
policy enforcement, offscreen snapshots, and VoiceOver accessibility.

## Overview

Create one shared ``TerminalRendering`` instance per application and attach
each ``TerminalSession`` to a ``TerminalCanvasView`` (AppKit / UIKit) or
``TerminalView`` (SwiftUI). Shaders compile from embedded package source by
default; system Menlo is used until you register bundled monospace families
with `TerminalFonts.register()` or ``TerminalResources/registerFontBundle(_:)``.

```swift
import TerminalHost
import TerminalUI

let rendering = try TerminalRendering()
let session = TerminalSession(launch: .loginShell(cwd: NSHomeDirectory()), startsAtFirstGrid: true)
let view = TerminalCanvasView(
  frame: .zero,
  session: session,
  rendering: rendering,
  clipboard: .general,
  configuration: TerminalViewConfiguration(fontSize: 13))
```

## Topics

### Views & SwiftUI

- ``TerminalCanvasView``
- ``TerminalView``
- ``TerminalViewConfiguration``

### Rendering & Resources

- ``TerminalRendering``
- ``TerminalResources``
- ``TerminalFonts``

### Editing, Find & Clipboard (macOS)

- ``ClipboardAccess``
- ``ClipboardReadAnswer``
- ``TerminalEditMenu``
- ``TerminalFindBar``
