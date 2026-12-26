# ``TerminalUI``

Metal-rendered terminal views for AppKit, UIKit, and SwiftUI with keyboard and
IME input, pointer selection, hyperlinks, find bar integration, clipboard
policy enforcement, offscreen snapshots, and VoiceOver accessibility.

## Overview

Create one shared ``TerminalRendering`` instance per application and attach
each `TerminalSession` (from `TerminalHost`) to a ``TerminalCanvasView``
(AppKit / UIKit) or ``TerminalView`` (SwiftUI). Shaders compile from embedded
package source by default; system Menlo is used until you register the optional
`TerminalFonts` product (using `import func TerminalFonts.register` when
importing alongside `TerminalUI`) or call
``TerminalResources/registerFontBundle(_:)``.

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

### Guides

- <doc:GettingStarted>
- <doc:AppearanceAndLifecycle>
- <doc:MenusClipboardAndResources>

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
