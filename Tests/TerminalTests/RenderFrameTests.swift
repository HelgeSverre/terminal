import Testing
import TerminalEngine

struct RenderFrameTests {
  @Test func reconstruct() throws {
    let terminal = try #require(HeadlessTerminal(columns: 12, rows: 3))
    var last = try #require(terminal.renderFrame())
    #expect(last.changedRows == [0, 1, 2])
    terminal.feed("\u{1b}[4:3mA")
    let edit = try #require(terminal.renderFrame(since: last))
    #expect(edit.changedRows == [0])
    #expect(edit.cells[0][0].underlineStyle == 3)
    terminal.feed("\u{1b}[?2026hX")
    #expect(terminal.renderFrame(since: last) == nil)
    for output in ["\u{1b}[?2026l", "\r\n2\r\n3\r\n4", "\u{1b}]4;1;#abcdef\u{7}",
                   "\u{1b}[?1049hnew", "\u{1b}[?1049l", "\u{1b}[?25l"] {
      terminal.feed(output)
      let frame = try #require(terminal.renderFrame(since: last))
      var cells = last.cells
      for index in frame.changedRows { cells[index] = frame.cells[index] }
      #expect(cells == terminal.screen()?.cells)
      last = frame
    }
    #expect(!last.cursorVisible)
    terminal.resize(columns: 15, rows: 4)
    #expect(terminal.renderFrame(since: last)?.changedRows == [0, 1, 2, 3])
  }

  @Test func croppedImage() throws {
    let terminal = try #require(HeadlessTerminal())
    terminal.feed("\u{1b}_Ga=T,f=24,s=2,v=1,i=12,x=1,w=1,h=1,z=-1;/wAAAP8A\u{1b}\\")
    let image = try #require(terminal.renderFrame()?.images.first)
    #expect(image.source == [1, 0, 1, 1])
    #expect(image.z == -1)
    #expect(terminal.pixels(of: image)?.count == 8)
  }
}
