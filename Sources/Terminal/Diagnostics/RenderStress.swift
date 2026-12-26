#if TERMINAL_DIAGNOSTICS
import AppKit
import TerminalHost

/// Lays out the window that `dev render-stress` measures. The streams and the
/// report are the tool's; the numbers come from `--frame-log`.
@MainActor enum RenderStress {
  /// `--render-stress SCRIPT` adds three panes that each run SCRIPT.
  nonisolated static let flag = "--render-stress"
  /// Keeps the window above others without taking the keyboard or the mouse:
  /// macOS shows no frames of a window that is covered.
  nonisolated static let floatFlag = "--float-window"

  static func start(window: TerminalWindow, arguments: [String]) {
    if arguments.contains(floatFlag), let window = window.window {
      window.level = .floating
      window.ignoresMouseEvents = true
      window.orderFrontRegardless()
    }
    guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return }
    let shell = LaunchSpec.shell
    let launch = LaunchSpec(executable: "/bin/sh", arguments: ["/bin/sh", arguments[index + 1]],
                            cwd: shell.cwd, launcher: shell.launcher)
    // After the first pane has its size.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
      guard let first = window.panes.first else { return }
      window.split(vertical: true, launch: launch)
      window.split(vertical: false, launch: launch)
      window.window?.makeFirstResponder(first)
      window.split(vertical: false, launch: launch)
    }
  }
}
#endif
