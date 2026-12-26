import SwiftUI
import TerminalFonts
import TerminalHost
import TerminalUI

@main
struct SwiftUIExampleApp: App {
  @State private var model = TerminalModel()

  init() {
    TerminalFontPack.register()
  }

  var body: some Scene {
    WindowGroup(model.title) {
      TerminalView(
        session: model.session,
        rendering: model.rendering,
        configuration: TerminalViewConfiguration(fontSize: 13))
        .onTerminalTitle { model.title = $0 }
        .onOpenLink { _ in false }
        .onCommandEvent { _ in }
        .onOSCEvent { _ in }
        .observedOSCCodes([9])
        .onTerminalResize { _, _ in }
        .onContextMenu { _ in }
        .onActivated {}
        .onFocused {}
        .onHoverLink { _ in }
        .showsLinkTargetPreview(true)
        .shouldHandleKeyEquivalent(TerminalEditMenu.isTextOnlyKey)
        .findBar(nil)
        .frame(minWidth: 640, minHeight: 400)
    }
  }
}

@MainActor
@Observable
final class TerminalModel {
  let rendering = try? TerminalRendering()
  let session = TerminalSession(
    launch: .loginShell(cwd: NSHomeDirectory()),
    startsAtFirstGrid: true)
  var title = "SwiftUI Terminal"
}
