import AppKit

/// What the cat is doing. Each mood maps to a MacPorts state.
enum CatMood: String, CaseIterable {
    private static let waveCycles = 2

    case sleeping   // everything up to date
    case checking   // quietly looking for updates
    case running    // busy: syncing, installing, upgrading
    case waving     // outdated ports are waiting
    case sad        // MacPorts missing, or a problem was found
    case happy      // an upgrade just finished

    /// Animation speed in frames per second.
    var fps: Double {
        switch self {
        case .sleeping: return 2.5
        case .checking: return 2
        case .running:  return 8
        case .waving:   return 4
        case .sad:      return 2
        case .happy:    return 5
        }
    }

    func frameIndex(at elapsed: TimeInterval, count: Int) -> Int {
        let frame = Int(max(0, elapsed) * fps)
        if self == .waving && frame >= Self.waveCycles * count { return 0 }
        return frame % count
    }

    func waveFrameDates(startingAt start: Date, count: Int) -> [Date] {
        (0...(Self.waveCycles * count)).map { start.addingTimeInterval(Double($0) / fps) }
    }

    func waveDuration(count: Int) -> TimeInterval { Double(Self.waveCycles * count) / fps }
}

/// Starts one wave when a check discovers a package or version that wasn't in the previous results.
struct UpdateWave {
    private var previous: Set<String> = []
    private(set) var startedAt: Date?

    mutating func observe(_ updates: Set<String>, at date: Date) {
        if !updates.isSubset(of: previous) { startedAt = date }
        previous = updates
    }
}

enum CatArt {
    private static let outline = NSColor(srgbRed: 0.25, green: 0.16, blue: 0.19, alpha: 1)
    private static let palette: [Character: NSColor] = [
        "o": outline,
        "#": NSColor(srgbRed: 1, green: 0.92, blue: 0.81, alpha: 1),
        "t": NSColor(srgbRed: 0.92, green: 0.56, blue: 0.33, alpha: 1),
        "x": outline,
        "+": NSColor(srgbRed: 1, green: 0.53, blue: 0.62, alpha: 1),
        "~": .systemTeal,
        "*": .systemOrange,
    ]

    /// Renders one pixel-art grid into an image.
    /// - Parameters:
    ///   - pixel: size of one art pixel in points.
    ///   - template: menu-bar style image that follows light/dark mode.
    static func image(_ grid: [String], pixel: CGFloat, template: Bool) -> NSImage {
        let rows = grid.map { Array($0) }
        let height = rows.count
        let width = rows.map(\.count).max() ?? 0
        let size = NSSize(width: CGFloat(width) * pixel, height: CGFloat(height) * pixel)

        let image = NSImage(size: size, flipped: true) { _ in
            for (y, row) in rows.enumerated() {
                for (x, ch) in row.enumerated() where ch != "." {
                    guard let color = template ? templateColor(for: ch) : palette[ch] else { continue }
                    color.setFill()
                    NSRect(x: CGFloat(x) * pixel, y: CGFloat(y) * pixel,
                           width: pixel, height: pixel).fill()
                }
            }
            return true
        }
        image.isTemplate = template
        return image
    }

    private static func templateColor(for cell: Character) -> NSColor? {
        switch cell {
        case "x": return nil   // face cutouts stay visible after macOS tints the image
        case "+", "~", "*": return .black.withAlphaComponent(0.65)
        default: return .black
        }
    }

    static func frames(for mood: CatMood, pixel: CGFloat, template: Bool) -> [NSImage] {
        (grids[mood] ?? []).map { image($0, pixel: pixel, template: template) }
    }
}
