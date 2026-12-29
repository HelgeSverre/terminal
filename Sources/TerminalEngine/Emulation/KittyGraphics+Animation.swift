#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif

extension KittyGraphicsStore {
  private static func blend(_ canvas: inout Data, width: Int, height: Int, pixels: Data, pixelWidth: Int,
                            pixelHeight: Int, at x: Int, _ y: Int, replace: Bool) {
    canvas.withUnsafeMutableBytes { target in
      pixels.withUnsafeBytes { source in
        let out = target.bindMemory(to: UInt8.self), input = source.bindMemory(to: UInt8.self)
        for row in 0..<pixelHeight where y + row >= 0 && y + row < height {
          for column in 0..<pixelWidth where x + column >= 0 && x + column < width {
            let from = (row * pixelWidth + column) * 4
            let to = ((y + row) * width + x + column) * 4
            guard from + 3 < input.count else { continue }
            let alpha = Int(input[from + 3])
            if replace || alpha == 255 {
              for channel in 0..<4 { out[to + channel] = input[from + channel] }
            } else if alpha > 0 {
              // Straight alpha over straight alpha.
              let below = Int(out[to + 3]), outAlpha = alpha + below * (255 - alpha) / 255
              for channel in 0..<3 {
                let value = (Int(input[from + channel]) * alpha + Int(out[to + channel]) * below * (255 - alpha) / 255)
                out[to + channel] = UInt8(outAlpha == 0 ? 0 : min(255, value / outAlpha))
              }
              out[to + 3] = UInt8(min(255, outAlpha))
            }
          }
        }
      }
    }
  }

  private static func upgradeIndexedToAlpha(_ samples: Data) -> Data {
    var upgraded = Data(capacity: samples.count * 2)
    for index in samples {
      upgraded.append(index)
      upgraded.append(255)
    }
    return upgraded
  }

  private static func copyIndexed(
    into canvas: inout Data, width: Int, height: Int, destAlpha: Bool,
    from source: Data, sourceWidth: Int, sourceAlpha: Bool,
    sourceX: Int, sourceY: Int, copyWidth: Int, copyHeight: Int,
    destX: Int, destY: Int
  ) {
    let destStride = destAlpha ? 2 : 1
    let sourceStride = sourceAlpha ? 2 : 1
    canvas.withUnsafeMutableBytes { target in
      source.withUnsafeBytes { input in
        let out = target.bindMemory(to: UInt8.self)
        let src = input.bindMemory(to: UInt8.self)
        for row in 0..<copyHeight {
          let ty = destY + row
          let sy = sourceY + row
          guard ty >= 0, ty < height, sy >= 0 else { continue }
          for column in 0..<copyWidth {
            let tx = destX + column
            let sx = sourceX + column
            guard tx >= 0, tx < width, sx >= 0, sx < sourceWidth else { continue }
            let from = (sy * sourceWidth + sx) * sourceStride
            let to = (ty * width + tx) * destStride
            guard from + sourceStride <= src.count, to + destStride <= out.count else { continue }
            out[to] = src[from]
            if destAlpha {
              out[to + 1] = sourceAlpha ? src[from + 1] : 255
            }
          }
        }
      }
    }
  }

  /// `a=f`: a new frame (or, with `r`, an existing one edited) made from a
  /// base frame `c` (or the background color `Y`) with the data put at
  /// `x`,`y`, blended unless `X=1`. `z` is how long it shows.
  func addFrame(
    _ id: UInt32,
    fields: [Character: String],
    decoded: (width: Int, height: Int, rgba: Data, indexed: Data?, indexedAlpha: Bool),
    context: KittyGraphicsContext
  ) -> Result<(Int, Int)?, KittyGraphicsError> {
    guard var image = images[id] else { return .failure(.notFound) }
    guard let edit = try? number(fields, "r", default: 0), let base = try? number(fields, "c", default: 0),
      let x = try? number(fields, "x", default: 0), let y = try? number(fields, "y", default: 0),
      let replace = try? number(fields, "X", default: 0), let background = UInt32(fields["Y"] ?? "0"),
      let gap = Int32(fields["z"] ?? "0") else { return .failure(.invalid) }
    guard edit <= image.frameCount, base <= image.frameCount else { return .failure(.notFound) }
    image.animation = playback(image).animation
    var canvas: Data
    var resultIndexed: Data? = nil
    var resultAlpha = false
    let coversCanvas = x == 0 && y == 0 && decoded.width >= image.width && decoded.height >= image.height
    let freshTransparentCanvas = edit == 0 && base == 0 && background == 0
    if let sourceIndexed = decoded.indexed,
       coversCanvas,
       replace == 1 || freshTransparentCanvas || (edit == 0 && base == 0 && !decoded.indexedAlpha) {
      resultAlpha = decoded.indexedAlpha
      if decoded.width == image.width && decoded.height == image.height {
        resultIndexed = sourceIndexed
      } else {
        var cropped = Data(count: image.width * image.height * (resultAlpha ? 2 : 1))
        Self.copyIndexed(
          into: &cropped, width: image.width, height: image.height, destAlpha: resultAlpha,
          from: sourceIndexed, sourceWidth: decoded.width, sourceAlpha: decoded.indexedAlpha,
          sourceX: 0, sourceY: 0, copyWidth: image.width, copyHeight: image.height,
          destX: 0, destY: 0)
        resultIndexed = cropped
      }
      canvas = indexedRGBA(resultIndexed!, alpha: resultAlpha)
    } else if let sourceIndexed = decoded.indexed,
              replace == 1,
              let baseSamples = edit > 0 ? image.indexedSamples(ofFrame: edit - 1)
                : base > 0 ? image.indexedSamples(ofFrame: base - 1) : nil {
      resultAlpha = baseSamples.alpha || decoded.indexedAlpha
      var dest = resultAlpha && !baseSamples.alpha ? Self.upgradeIndexedToAlpha(baseSamples.data) : baseSamples.data
      Self.copyIndexed(
        into: &dest, width: image.width, height: image.height, destAlpha: resultAlpha,
        from: sourceIndexed, sourceWidth: decoded.width, sourceAlpha: decoded.indexedAlpha,
        sourceX: 0, sourceY: 0, copyWidth: decoded.width, copyHeight: decoded.height,
        destX: x, destY: y)
      resultIndexed = dest
      canvas = indexedRGBA(dest, alpha: resultAlpha)
    } else {
      if edit > 0 { canvas = image.pixels(ofFrame: edit - 1) }
      else if base > 0 { canvas = image.pixels(ofFrame: base - 1) }
      else {
        let color: [UInt8] = [UInt8(background >> 24), UInt8(background >> 16 & 255), UInt8(background >> 8 & 255), UInt8(background & 255)]
        canvas = Data((0..<(image.width * image.height)).flatMap { _ in color })
      }
      Self.blend(&canvas, width: image.width, height: image.height, pixels: decoded.rgba, pixelWidth: decoded.width,
                 pixelHeight: decoded.height, at: x, y, replace: replace == 1)
    }
    guard serial < UInt64.max else { return .failure(.noSpace) }
    let newFrameBytes = canvas.count + (resultIndexed?.count ?? 0)
    if edit > 0 {
      let oldFrameBytes = image.frameBytes(ofFrame: edit - 1)
      let delta = newFrameBytes - oldFrameBytes
      if delta > 0 {
        do { try makeRoom(replacing: id, size: image.totalBytes + delta, context: context) } catch { return .failure(.noSpace) }
      }
      serial += 1
      if edit == 1 {
        if gap != 0 { image.animation.firstGap = Int(gap) }
        image.generation = serial
        image.rgba = canvas
        image.indexed = resultIndexed
        image.indexedAlpha = resultIndexed != nil ? resultAlpha : false
      } else {
        image.frames[edit - 2] = Frame(
          rgba: canvas,
          indexed: resultIndexed,
          indexedAlpha: resultIndexed != nil ? resultAlpha : false,
          generation: serial,
          gap: gap == 0 ? image.frames[edit - 2].gap : Int(gap))
      }
      bytes += delta
    } else {
      guard image.frameCount < Self.maximumFrames else { return .failure(.noSpace) }
      // Room for one more frame; the image itself is never evicted for it.
      do { try makeRoom(replacing: id, size: image.totalBytes + newFrameBytes, context: context) } catch { return .failure(.noSpace) }
      serial += 1
      image.frames.append(Frame(
        rgba: canvas,
        indexed: resultIndexed,
        indexedAlpha: resultIndexed != nil ? resultAlpha : false,
        generation: serial,
        gap: Int(gap)))
      bytes += newFrameBytes
    }
    images[id] = image
    return .success(nil)
  }

  /// `a=a`: `s` sets the state, `c` the frame shown, `r` with `z` one
  /// frame's gap, and `v` the number of loops.
  func control(_ id: UInt32, _ fields: [Character: String]) -> Result<(Int, Int)?, KittyGraphicsError> {
    guard var image = images[id] else { return .failure(.notFound) }
    guard let state = try? number(fields, "s", default: 0), state <= 3,
      let current = try? number(fields, "c", default: 0), current <= image.frameCount,
      let frame = try? number(fields, "r", default: 0), frame <= image.frameCount,
      let loops = try? number(fields, "v", default: 0), let gap = Int32(fields["z"] ?? "0")
    else { return .failure(.invalid) }
    // The frame playing now becomes the starting point for what follows.
    image.animation = playback(image).animation
    if frame > 0, gap != 0 {
      if frame == 1 { image.animation.firstGap = Int(gap) } else { image.frames[frame - 2].gap = Int(gap) }
    }
    if current > 0, image.animation.current != current - 1 {
      image.animation.current = current - 1
      image.animation.since = now
    }
    if loops > 0 { image.animation.loops = loops == 1 ? 0 : loops - 1; image.animation.loopsDone = 0 }
    if state > 0 {
      if image.animation.state == 1, state != 1 { image.animation.since = now }
      image.animation.state = state
      if state == 1 { image.animation.loopsDone = 0 }
    }
    images[id] = image
    return .success(nil)
  }

  /// `a=c`: copies a `w` by `h` rectangle at `X`,`Y` of frame `r` to `x`,`y`
  /// of frame `c`, blended unless `C=1`.
  func compose(_ id: UInt32, _ fields: [Character: String], context: KittyGraphicsContext) -> Result<(Int, Int)?, KittyGraphicsError> {
    guard var image = images[id] else { return .failure(.notFound) }
    guard let from = try? number(fields, "r", default: 1), let to = try? number(fields, "c", default: 1),
      let x = try? number(fields, "X", default: 0), let y = try? number(fields, "Y", default: 0),
      let targetX = try? number(fields, "x", default: 0), let targetY = try? number(fields, "y", default: 0),
      let width = try? number(fields, "w", default: 0), let height = try? number(fields, "h", default: 0),
      let replace = try? number(fields, "C", default: 0), replace <= 1 else { return .failure(.invalid) }
    guard (1...image.frameCount).contains(from), (1...image.frameCount).contains(to) else { return .failure(.notFound) }
    let w = width == 0 ? image.width : width, h = height == 0 ? image.height : height
    guard x + w <= image.width, y + h <= image.height, targetX + w <= image.width, targetY + h <= image.height,
      w > 0, h > 0, serial < UInt64.max else { return .failure(.invalid) }
    guard from != to || x + w <= targetX || targetX + w <= x || y + h <= targetY || targetY + h <= y
    else { return .failure(.invalid) }
    var canvas: Data
    var resultIndexed: Data? = nil
    var resultAlpha = false
    let sourceSamples = image.indexedSamples(ofFrame: from - 1)
    let destSamples = image.indexedSamples(ofFrame: to - 1)
    if replace == 1, let sourceSamples,
       targetX == 0 && targetY == 0 && w == image.width && h == image.height {
      resultIndexed = sourceSamples.data
      resultAlpha = sourceSamples.alpha
      canvas = indexedRGBA(sourceSamples.data, alpha: sourceSamples.alpha)
    } else if replace == 1, let sourceSamples, let destSamples {
      resultAlpha = destSamples.alpha || sourceSamples.alpha
      var dest = resultAlpha && !destSamples.alpha ? Self.upgradeIndexedToAlpha(destSamples.data) : destSamples.data
      Self.copyIndexed(
        into: &dest, width: image.width, height: image.height, destAlpha: resultAlpha,
        from: sourceSamples.data, sourceWidth: image.width, sourceAlpha: sourceSamples.alpha,
        sourceX: x, sourceY: y, copyWidth: w, copyHeight: h,
        destX: targetX, destY: targetY)
      resultIndexed = dest
      canvas = indexedRGBA(dest, alpha: resultAlpha)
    } else {
      canvas = image.pixels(ofFrame: to - 1)
      let source = image.pixels(ofFrame: from - 1)
      // Only the rectangle: rows of the source frame starting at x, y.
      var rectangle = Data(capacity: w * h * 4)
      for row in 0..<h {
        let start = ((y + row) * image.width + x) * 4
        rectangle.append(source[start..<(start + w * 4)])
      }
      Self.blend(&canvas, width: image.width, height: image.height, pixels: rectangle, pixelWidth: w, pixelHeight: h,
                 at: targetX, targetY, replace: replace == 1)
    }
    let oldFrameBytes = image.frameBytes(ofFrame: to - 1)
    let newFrameBytes = canvas.count + (resultIndexed?.count ?? 0)
    let delta = newFrameBytes - oldFrameBytes
    if delta > 0 {
      do { try makeRoom(replacing: id, size: image.totalBytes + delta, context: context) } catch { return .failure(.noSpace) }
    }
    serial += 1
    if to == 1 {
      image.generation = serial
      image.rgba = canvas
      image.indexed = resultIndexed
      image.indexedAlpha = resultIndexed != nil ? resultAlpha : false
    } else {
      image.frames[to - 2] = Frame(
        rgba: canvas,
        indexed: resultIndexed,
        indexedAlpha: resultIndexed != nil ? resultAlpha : false,
        generation: serial,
        gap: image.frames[to - 2].gap)
    }
    bytes += delta
    images[id] = image
    return .success(nil)
  }

  /// The frame an image shows now, advancing a running animation by the
  /// time since its frame began.
  func shownFrame(_ id: UInt32) -> Int {
    guard let image = images[id], image.frameCount > 1 else { return 0 }
    return playback(image).animation.current
  }
  /// The frame shown at `now`, and when the next one is due (nil when none is).
  func playback(_ image: Image) -> (animation: Animation, next: UInt64?) {
    var animation = image.animation
    let count = image.frameCount
    animation.current = min(animation.current, count - 1)
    guard animation.state != 1, count > 1 else { return (animation, nil) }
    let total = (0..<count).reduce(UInt64(0)) { $0 + image.gap(ofFrame: $1) }
    guard total > 0 else { return (animation, nil) }
    // `loops` plays through that many times, so one fewer wrap to the start.
    var loopsLeft = animation.state == 3 && animation.loops > 0 ? max(0, animation.loops - 1 - animation.loopsDone) : -1
    // Whole loops at once, so a long-running animation costs no more to place.
    if animation.state == 3, now >= animation.since {
      let elapsedLoops = (now - animation.since) / total
      let skipped = loopsLeft < 0 ? elapsedLoops : min(elapsedLoops, UInt64(loopsLeft))
      animation.since += skipped * total
      if loopsLeft >= 0 {
        loopsLeft -= Int(skipped)
        animation.loopsDone += Int(skipped)
      }
    }
    // After skipping whole cycles, at most one cycle remains. Gapless frames
    // advance at the same timestamp without producing a zero-delay timer loop.
    for _ in 0...count {
      let gap = image.gap(ofFrame: animation.current)
      if animation.current == count - 1 {
        if animation.state == 2 || loopsLeft == 0 { return (animation, nil) }
      }
      let (due, overflow) = animation.since.addingReportingOverflow(gap)
      guard !overflow else { return (animation, nil) }
      if due > now { return (animation, due) }
      animation.since = due
      if animation.current == count - 1 {
        animation.current = 0
        if loopsLeft > 0 { loopsLeft -= 1; animation.loopsDone += 1 }
      } else { animation.current += 1 }
    }
    return (animation, nil)
  }
  /// The earliest time an animation on screen changes frame.
  func nextFrameTime(alternate: Bool) -> UInt64? {
    let shown = Set(placements.filter { $0.virtual || $0.alternate == alternate }.map(\.image))
    return shown.compactMap { id in images[id].flatMap { $0.frameCount > 1 ? playback($0).next : nil } }.min()
  }

}
