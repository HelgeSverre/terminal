## Painting changed rows

```swift
let terminal = HeadlessTerminal(columns: 160, rows: 48)!
var painted = terminal.renderFrame()
terminal.feed("hello")
if let next = terminal.renderFrame(since: painted) {
    for row in next.changedRows { print(row, next.rows[row]) }
    painted = next
}
```

Keep the last painted screen. Passing nil requests a full frame. During synchronized
output a nil result leaves the old frame valid. Screens own immutable rows and
can skip intermediate updates. Composite cursor, search, selection and images
each time, even when changedRows is empty. Load image pixels on the terminal's
queue while the image generation is live. Cache by ID and generation per terminal.
