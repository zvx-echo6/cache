import CoreGraphics
import Foundation

/// How a car screen stands to the two extras (the route mini map and the climb ahead), measured from the room CarPlay
/// reports (CarExtras.layout), never from a list of screens. The same measure and the same number as the Android car's
/// (CarOverlayPainter.extrasMeasure); the names are its names, as the log writes them.
enum CarScreenClass: String {
  /// The two do not both fit at full size beside the vehicle and the road ahead: never on the car.
  case small = "SMALL"
  /// They fit, but take more than CarExtras.bigMaxShare of the free map: on the car, except while the phone's drive screen
  /// shows.
  case between = "IN_BETWEEN"
  /// They fit and take no more than that: always on the car.
  case big = "BIG"
}

/// The two extras on the car's map: where they go, which class a screen is in, and when they fade. Pure sums; the drawing is
/// CarExtrasView's. The Android car draws the same two pieces (CarOverlayPainter.kt); the sizes here are its sizes.
///
/// Where they go: inside the free map (what CarPlay's bar, panel, buttons and dock leave), never in the vehicle's column.
/// The Android car's two layouts (CarOverlayPainter.modeFor), placed where CarPlay leaves room: Android puts its pieces in
/// the host's left column, between its turn card and its arrival card; on CarPlay that column is Apple's panel, so the
/// pieces sit at the bottom of the free map instead, right beside Apple's estimates and level with their bottom.
///  - One box, where the free map beside the vehicle's column is wide enough for the box and high enough for it with the
///    Android cushion above and below: the mini map on top and the climb under it (label, figure, grade line, shape) in one
///    card, at the free map's bottom leading corner.
///  - Split, everywhere else: the climb as the one-line card in that corner, and the mini map as a tile in the bottom
///    trailing corner, its right edge on the free map's (beside CarPlay's map buttons), as Android's tile is.
/// The vehicle is where the guidance camera draws it (the middle of the free map sideways, low in it), and its column is
/// the marker with a little free map on each side, up to the top: the road ahead.
enum CarExtras {
  /// THE ONE PLACE that takes the mini map and the climb off CarPlay's map: false here, and nothing of them is drawn on
  /// any car screen (the grade marker on the route, which is map content, stays).
  static let onMap = true

  // ---- the named numbers, in points ---------------------------------------------------------------------------------

  /// One CarPlay point for two of the Android car's own pixels: a CarPlay screen has about half as many points across as
  /// the Android car has pixels, and CarPlay's small text is about 12 points where the Android host's is 24 pixels.
  static let scale: Double = 0.5
  /// Free map kept between a piece and the free map's edge.
  static let margin: Double = 16 * scale
  /// The mini map's tile, at its one size.
  static let miniWidth: Double = 220 * scale
  static let miniHeight: Double = 140 * scale
  /// The one box (Android's BOX_W, MINI_H over BOX_CLIMB_H), and the least free map kept above and below it for the box
  /// to be used (BOX_CUSHION_MIN): with less, the split layout.
  static let boxWidth: Double = 260 * scale
  static let boxClimbHeight: Double = 116 * scale
  static let boxCushion: Double = 40 * scale
  /// The climb in the box: its padding, the gap before the shape, and the shape's height; the label, the figure (bold) and
  /// the grade line (semibold); from the label's baseline to the figure's, and from the figure's to the grade line's.
  static let boxPadX: Double = 14 * scale
  static let boxPadTop: Double = 10 * scale
  static let climbGap: Double = 12 * scale
  static let shapeHeight: Double = 52 * scale
  static let shapeMinWidth: Double = 60 * scale
  static let climbLabelSize: Double = 24 * scale
  static let climbFigureSize: Double = 34 * scale
  static let climbGradeSize: Double = 24 * scale
  static let climbFigureDrop: Double = 37 * scale
  static let climbGradeDrop: Double = 29 * scale
  /// The climb's one-line card: its height, and the least and the most it is wide.
  static let lineHeight: Double = 64 * scale
  static let lineMinWidth: Double = 200 * scale
  static let lineMaxWidth: Double = 400 * scale
  /// The vehicle's marker (the arrow, Android's 30 pixels wide, reaching 15 below the position, at this scale) and the free
  /// map kept on each side of it and of the road ahead.
  static let markerHalf: Double = 15 * scale
  static let markerBelow: Double = 15 * scale
  static let vehicleSide: Double = 16 * scale
  /// The guidance camera leaves this share of the free map's height above the position (CarMapViewController.placeCamera).
  static let topShare: Double = 0.35
  /// The most of the free map the two may take on a screen that always carries them: at or below it the screen is big,
  /// above it in-between. The Android car's number (EXTRAS_BIG_MAX_SHARE). Change it here and nowhere else.
  static let bigMaxShare: Double = 0.15
  /// The one pause before a fade starts, and the fade.
  static let pauseSeconds: Double = 2
  static let fadeSeconds: Double = 0.5

  // ---- where they go, and the screen's class ------------------------------------------------------------------------

  /// The Android car's two layouts (CarOverlayMode).
  enum Mode: String { case oneBox = "one box", split = "split" }

  struct Layout: Equatable {
    let mode: Mode
    /// The mini map and the climb in the car window's points. In the one box they are its upper and lower part (each keeps
    /// its place when the other is not drawn); split, the tile and the one-line card. Both nil where the two do not both fit.
    let mini: CGRect?
    let climb: CGRect?
    /// Whether both fit at full size, clear of the vehicle and the road ahead.
    let fits: Bool
    /// The area the pieces take as placed (of whichever could be placed), and the free map's area, in square points.
    let extrasArea: Double
    let freeArea: Double
    let screenClass: CarScreenClass

    /// The share of the free map the pieces take.
    var share: Double { freeArea > 0 ? extrasArea / freeArea : 1 }

    /// The measure in a line, in the shape the Android car logs it, with the layout.
    var words: String {
      "\(screenClass.rawValue) (they \(fits ? "fit" : "do not fit"); \(Int(extrasArea.rounded())) pt of \(Int(freeArea.rounded())) pt free map, \(Int((share * 100).rounded())) %; \(mode.rawValue))"
    }
  }

  /// Where the guidance camera draws the position in the free map.
  static func vehiclePoint(_ free: CGRect) -> CGPoint {
    CGPoint(x: free.midX, y: free.minY + free.height * CGFloat((1 + topShare) / 2))
  }

  /// What no piece may cover: the marker with free map on each side, and the column above it up to the top (the road ahead).
  static func keepClear(_ free: CGRect) -> CGRect {
    let v = vehiclePoint(free)
    let half = CGFloat(markerHalf + vehicleSide)
    return CGRect(x: v.x - half, y: free.minY, width: 2 * half, height: v.y + CGFloat(markerBelow) - free.minY)
  }

  /// The one box's place: its leading edge `margin` in from the free map's, its bottom `margin` above the free map's (level
  /// with Apple's estimates beside it).
  static func boxPlace(_ free: CGRect) -> CGRect {
    let h = CGFloat(miniHeight + boxClimbHeight)
    return CGRect(x: free.minX + CGFloat(margin), y: free.maxY - CGFloat(margin) - h, width: CGFloat(boxWidth), height: h)
  }

  /// Which layout this free map gets (Android's modeFor): the one box when it lies clear of the vehicle's column and the
  /// free map is as high as the box with `boxCushion` above and below; split otherwise. From the room alone, so it holds for
  /// the drive whether a climb is there or not.
  static func mode(free: CGRect) -> Mode {
    let box = boxPlace(free)
    let wide = box.maxX <= keepClear(free).minX
    let high = Double(free.height) >= miniHeight + boxClimbHeight + 2 * boxCushion
    return wide && high ? .oneBox : .split
  }

  /// The two pieces in `free` (the free map while guiding: the room CarPlay leaves the map, its safe area), and the
  /// screen's class from them. They FIT when both can be placed at full size clear of the vehicle and the road ahead: the
  /// whole box, or the one-line card and the full tile. They TAKE the area of the pieces as placed (the whole box). Small:
  /// they do not fit. In-between: they take more than `bigMaxShare` of the free map. Big: otherwise. Android's measure.
  static func layout(free: CGRect) -> Layout {
    let freeArea = Double(max(0, free.width) * max(0, free.height))
    if freeArea <= 0 { return Layout(mode: .split, mini: nil, climb: nil, fits: false, extrasArea: 0, freeArea: 0, screenClass: .small) }
    let keep = keepClear(free)
    let edge = CGFloat(margin)
    let chosen = mode(free: free)
    if chosen == .oneBox {
      let box = boxPlace(free)
      let split = box.minY + CGFloat(miniHeight)
      let mini = CGRect(x: box.minX, y: box.minY, width: box.width, height: CGFloat(miniHeight))
      let climb = CGRect(x: box.minX, y: split, width: box.width, height: box.maxY - split)
      let area = Double(box.width * box.height)
      let screen: CarScreenClass = area > bigMaxShare * freeArea ? .between : .big
      return Layout(mode: chosen, mini: mini, climb: climb, fits: true, extrasArea: area, freeArea: freeArea, screenClass: screen)
    }
    var mini: CGRect?
    let tile = CGRect(
      x: free.maxX - CGFloat(miniWidth), y: free.maxY - edge - CGFloat(miniHeight), width: CGFloat(miniWidth), height: CGFloat(miniHeight))
    if tile.minX >= keep.maxX && tile.minY >= free.minY + edge {
      mini = tile
    }
    var climb: CGRect?
    let left = free.minX + edge
    let right = min(keep.minX, left + CGFloat(lineMaxWidth))
    let top = free.maxY - edge - CGFloat(lineHeight)
    if right - left >= CGFloat(lineMinWidth) && top >= free.minY + edge {
      climb = CGRect(x: left, y: top, width: right - left, height: CGFloat(lineHeight))
    }
    let fits = mini != nil && climb != nil
    var extras: Double = 0
    if let a = mini { extras += Double(a.width * a.height) }
    if let b = climb { extras += Double(b.width * b.height) }
    let screen: CarScreenClass = !fits ? .small : (extras > bigMaxShare * freeArea ? .between : .big)
    return Layout(
      mode: chosen, mini: fits ? mini : nil, climb: fits ? climb : nil, fits: fits, extrasArea: extras, freeArea: freeArea, screenClass: screen)
  }

  /// How a screen of this class carries the two, in the word the car side tells the phone (the method `extras` on the car
  /// channel, `carries`): the phone shows them itself for "never", while its drive screen shows for "unlessPhone", and
  /// not at all for "always". With the two taken off the map (`onMap`), every screen is "never".
  static func carriesWord(_ screen: CarScreenClass) -> String {
    if !onMap { return "never" }
    switch screen {
    case .small: return "never"
    case .between: return "unlessPhone"
    case .big: return "always"
    }
  }

  /// Whether a screen of this class carries the two at this moment: a small one never, a big one always, an in-between one
  /// except while the phone's drive screen shows (`phoneDrive`, the phone's own word for it in the trip).
  static func carries(_ screen: CarScreenClass, phoneDrive: Bool) -> Bool {
    switch screen {
    case .small: return false
    case .big: return true
    case .between: return !phoneDrive
    }
  }

  // ---- the road notes: the section chip and the callout or hazard card (Android's noteColumn) ------------------------------

  /// The chip's height, the gap under it, and the card's height under it (the one-line card's): the Android car's, at this scale.
  static let noteChipHeight: Double = 44 * scale
  static let noteGap: Double = 8 * scale

  /// The column the road notes are drawn in: the top leading corner of the free map, `margin` in, from the chip's top down to the
  /// room for the card under it, as wide as `lineMaxWidth` allows without reaching the vehicle's column (`keepClear`). It is
  /// inside the free map, so never over CarPlay's own maneuver panel, and above the climb and the mini map. Nil where it is
  /// narrower than `lineMinWidth` or too low for both.
  static func noteColumn(free: CGRect) -> CGRect? {
    if free.width <= 0 || free.height <= 0 { return nil }
    let keep = keepClear(free)
    let edge = CGFloat(margin)
    let left = free.minX + edge
    let limit = free.maxX - edge
    let right = min(left + CGFloat(lineMaxWidth), left >= keep.maxX ? limit : min(limit, keep.minX))
    let top = free.minY + edge
    let height = CGFloat(noteChipHeight + noteGap + lineHeight)
    if right - left < CGFloat(lineMinWidth) || top + height > free.maxY { return nil }
    return CGRect(x: left, y: top, width: right - left, height: height)
  }

  // ---- the mini map's picture ---------------------------------------------------------------------------------------

  /// The route's points ([latitude, longitude]) in a box, one scale, centred, with `pad` around: longitude narrowed by the
  /// cosine of the middle latitude. No tiles, no labels.
  static func project(_ points: [[Double]], in box: CGRect, pad: CGFloat) -> [CGPoint] {
    if points.isEmpty { return [] }
    let lat0: Double = points.map { $0[0] }.reduce(0, +) / Double(points.count)
    let kx: Double = cos(lat0 * Double.pi / 180)
    let xs: [Double] = points.map { $0[1] * kx }
    let ys: [Double] = points.map { -$0[0] }
    let minX = xs.min() ?? 0
    let minY = ys.min() ?? 0
    let w: Double = max((xs.max() ?? 0) - minX, 1e-9)
    let h: Double = max((ys.max() ?? 0) - minY, 1e-9)
    let aw = Double(box.width - 2 * pad)
    let ah = Double(box.height - 2 * pad)
    let s: Double = min(aw / w, ah / h)
    let ox: Double = Double(box.minX + pad) + (aw - w * s) / 2
    let oy: Double = Double(box.minY + pad) + (ah - h * s) / 2
    var out: [CGPoint] = []
    for i in points.indices {
      out.append(CGPoint(x: ox + (xs[i] - minX) * s, y: oy + (ys[i] - minY) * s))
    }
    return out
  }

  /// The first `fraction` of a line (by length), ending exactly there.
  static func cut(_ points: [CGPoint], fraction: Double) -> [CGPoint] {
    guard let first = points.first else { return [] }
    if points.count < 2 || fraction <= 0 { return [first] }
    var along: [Double] = [0]
    for i in 1..<points.count {
      let dx = Double(points[i].x - points[i - 1].x)
      let dy = Double(points[i].y - points[i - 1].y)
      along.append(along[i - 1] + (dx * dx + dy * dy).squareRoot())
    }
    let target: Double = (along.last ?? 0) * min(max(fraction, 0), 1)
    var out: [CGPoint] = [first]
    for i in 1..<points.count {
      if along[i] <= target {
        out.append(points[i])
        continue
      }
      let part: Double = along[i] - along[i - 1]
      let t: Double = part <= 0 ? 0 : (target - along[i - 1]) / part
      let x = Double(points[i - 1].x) + Double(points[i].x - points[i - 1].x) * t
      let y = Double(points[i - 1].y) + Double(points[i].y - points[i - 1].y) * t
      out.append(CGPoint(x: x, y: y))
      break
    }
    return out
  }

  // ---- the climb's shape and line -----------------------------------------------------------------------------------

  /// The shape's whole height stands for at least this much rise, in meters, so a small rise draws low and a flat road flat.
  static let shapeMinRiseM: Double = 100

  /// Where a height is drawn between `top` (high) and `bottom` (low), for a stretch whose heights run from `lo` to `hi`.
  static func shapeY(_ heightM: Double, lo: Double, hi: Double, top: Double, bottom: Double) -> Double {
    let span: Double = max(hi - lo, shapeMinRiseM)
    return (top + bottom) / 2 - ((heightM - (lo + hi) / 2) / span) * (bottom - top)
  }

  /// What the one-line card holds, most first.
  enum LineForm: Equatable { case shapeFigureGradeDistance, figureGradeDistance, figureGrade, figure }

  /// What a line `avail` wide holds at its fixed text sizes: the figure always; then the grade; then the distance; the
  /// shape only when all three fit beside it. So the shape is the first to go and the distance the next.
  static func lineForm(avail: Double, figureW: Double, gradeDistanceW: Double?, gradeW: Double?) -> LineForm {
    let gap: Double = 12 * scale
    if let both = gradeDistanceW {
      let inset: Double = (28 - 16) * scale
      if inset + 60 * scale + gap + figureW + gap + both <= avail { return .shapeFigureGradeDistance }
      if figureW + gap + both <= avail { return .figureGradeDistance }
    }
    if let grade = gradeW, figureW + gap + grade <= avail { return .figureGrade }
    return .figure
  }
}

/// When the two extras fade on an in-between screen. The phone says at once whether its drive screen shows; the car waits one
/// pause before it follows, so a quick flip on the phone and back changes nothing on the car, and then fades. Pure: the
/// clock is handed in.
struct CarExtrasFade: Equatable {
  /// What the car shows, or is fading to.
  private(set) var shown: Bool
  /// What it should show, as last told, and since when.
  private(set) var wanted: Bool
  private var wantedSince: Double = 0

  init(shown: Bool) {
    self.shown = shown
    wanted = shown
  }

  /// The plain truth, as it comes. A change back to what the car shows, inside the pause, ends the wait.
  mutating func want(_ on: Bool, at now: Double) {
    if on == wanted { return }
    wanted = on
    wantedSince = now
  }

  /// When to look again (the end of the pause), or nil with nothing waiting.
  var due: Double? {
    wanted == shown ? nil : wantedSince + CarExtras.pauseSeconds
  }

  /// At `now`: whether a fade starts (the pause has run out), and to what. Nil when nothing starts.
  mutating func start(at now: Double) -> Bool? {
    guard let due = due, now >= due else { return nil }
    shown = wanted
    return shown
  }

  /// With no pause and no fade: what the car shows from now (a new drive, a new screen).
  mutating func set(_ on: Bool) {
    shown = on
    wanted = on
  }
}

/// Which road-note card shows, and for how long (the Android car's CarCardClock): a note is shown for about ten seconds from the
/// moment the car first sees it, and not again while the phone keeps sending the same one, because the phone pushes a trip only when
/// something changes. A hazard outranks a callout. Pure sums on a clock that is handed in.
final class CarCardClock {
  static let shownSeconds: Double = 10

  private var callout: CarNote?
  private var calloutAt: Double = 0
  private var hazard: CarNote?
  private var hazardAt: Double = 0

  /// Takes what `trip` carries as of `now`. Nothing is kept while the trip is not guiding or has arrived.
  func update(_ trip: CarTrip, now: Double) {
    let live = trip.guiding && !trip.arrived
    let c = live ? trip.callout : nil
    let h = live ? trip.hazard : nil
    if c != callout {
      callout = c
      calloutAt = now
    }
    if h != hazard {
      hazard = h
      hazardAt = now
    }
  }

  /// The card at `now`: the hazard if its time is not over, else the callout if its time is not over, else none.
  func card(now: Double) -> (note: CarNote, hazard: Bool)? {
    if let h = hazard, now - hazardAt < Self.shownSeconds { return (h, true) }
    if let c = callout, now - calloutAt < Self.shownSeconds { return (c, false) }
    return nil
  }

  /// How long from `now` until the card next changes by itself (a time running out), or nil while nothing will.
  func nextIn(now: Double) -> Double? {
    var left: [Double] = []
    if hazard != nil { left.append(hazardAt + Self.shownSeconds - now) }
    if callout != nil { left.append(calloutAt + Self.shownSeconds - now) }
    return left.filter { $0 > 0 }.min()
  }
}
