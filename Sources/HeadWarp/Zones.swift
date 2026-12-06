import AppKit
import ApplicationServices
import CoreGraphics

/// Coarse "which part of my desk am I facing" classifier. Each display is a zone,
/// and very wide displays (like a 21:9 ultrawide) are split into a left and right half.
/// Nearest centroid with a shared covariance (LDA), so correlated signals like head pitch
/// and face position combine instead of being counted twice.
struct ZoneModel: Codable {
    struct DistanceCentroid: Codable {
        var faceWidth: Double
        var centroid: [Double]
    }

    enum CalibrationError: LocalizedError, Equatable {
        case insufficientSamples
        case indistinctDistances
        case invalidMeasurements

        var errorDescription: String? {
            switch self {
            case .insufficientSamples: return "face/eyes were not detected often enough at every distance"
            case .indistinctDistances: return "seating distances were too similar; move noticeably closer and farther between rounds"
            case .invalidMeasurements: return "face measurements were invalid; check the camera and try again"
            }
        }
    }

    var rects: [CGRect]
    var names: [String]
    var centroids: [[Double]]
    var stds: [Double]
    /// Inverse pooled correlation matrix of the standardized features. Nil for older saved models.
    var invCov: [[Double]]?
    /// The camera the model was calibrated with; another camera sees the face from a different angle.
    var cameraID: String?
    /// Per-zone anchors ordered by apparent face width. Nil for single-distance calibrations.
    var distanceCentroids: [[DistanceCentroid]]?

    /// Multipliers for the squared distance per "favor" level in the Sensitivity menu.
    static let favorFactors: [Double] = [1, 0.7, 0.5, 0.35]
    static let favorTitles = ["Normal", "More sensitive", "Much more sensitive", "Strongly preferred"]

    static func zones(for screens: [CGRect], names: [String]) -> [(CGRect, String)] {
        zip(screens, names).flatMap { rect, name -> [(CGRect, String)] in
            guard rect.width / rect.height > 2 else { return [(rect, name)] }
            let half = rect.width / 2
            return [(CGRect(x: rect.minX, y: rect.minY, width: half, height: rect.height), "\(name) left"),
                    (CGRect(x: rect.minX + half, y: rect.minY, width: half, height: rect.height), "\(name) right")]
        }
    }

    static func vector(_ f: FaceFeatures) -> [Double] {
        [f.yaw, f.pitch, f.pupilX, f.pupilY, f.faceX, f.faceY]
    }

    static func fit(rounds: [[[FaceFeatures]]], zones: [(CGRect, String)]) throws -> ZoneModel {
        guard !zones.isEmpty, rounds.count >= 2,
              rounds.allSatisfy({ $0.count == zones.count && $0.allSatisfy { $0.count >= 10 } }) else {
            throw CalibrationError.insufficientSamples
        }
        guard rounds.allSatisfy({ $0.allSatisfy { $0.allSatisfy {
            $0.faceWidth.isFinite && $0.faceWidth > 0 && $0.faceWidth <= 1 && vector($0).allSatisfy(\.isFinite)
        } } }) else { throw CalibrationError.invalidMeasurements }

        let k = 6
        let anchors = zones.indices.map { zone in
            rounds.map { round -> DistanceCentroid in
                let vectors = round[zone].map(vector)
                return DistanceCentroid(
                    faceWidth: Double(median(round[zone].map { CGFloat($0.faceWidth) })),
                    centroid: (0..<k).map { j in Double(median(vectors.map { CGFloat($0[j]) })) }
                )
            }.sorted { $0.faceWidth < $1.faceWidth }
        }
        // Closely spaced anchors amplify measurement noise instead of learning a distance change.
        guard anchors.allSatisfy({ zip($0, $0.dropFirst()).allSatisfy {
            $1.faceWidth >= $0.faceWidth * 1.05
        } }) else { throw CalibrationError.indistinctDistances }

        let centroids = anchors.map { group in
            (0..<k).map { j in group.reduce(0) { $0 + $1.centroid[j] } / Double(group.count) }
        }
        let residuals = zones.indices.flatMap { zone in
            rounds.flatMap { $0[zone] }.map { features in
                zip(vector(features), interpolate(anchors[zone], faceWidth: features.faceWidth)).map { $0 - $1 }
            }
        }
        let total = Double(residuals.count)
        let stds = (0..<k).map { j -> Double in
            let ss = residuals.reduce(0.0) { $0 + pow($1[j], 2) }
            return max(sqrt(ss / total), 1e-6)
        }
        var corr = Array(repeating: Array(repeating: 0.0, count: k), count: k)
        for residual in residuals {
            let z = (0..<k).map { residual[$0] / stds[$0] }
            for a in 0..<k { for b in 0..<k { corr[a][b] += z[a] * z[b] / total } }
        }
        // Shrinkage keeps the inverse stable when features are nearly collinear.
        for a in 0..<k { for b in 0..<k { corr[a][b] = corr[a][b] * 0.9 + (a == b ? 0.1 : 0) } }
        guard let invCov = invert(corr) else { throw CalibrationError.invalidMeasurements }
        let model = ZoneModel(rects: zones.map(\.0), names: zones.map(\.1), centroids: centroids,
                              stds: stds, invCov: invCov, distanceCentroids: anchors)
        guard model.isValid else { throw CalibrationError.invalidMeasurements }
        return model
    }

    func classify(_ samples: [FaceSample], favor: [Int] = []) -> Int? {
        guard !samples.isEmpty else { return nil }
        let vectors = samples.map { Self.vector($0.features) }
        let v = (0..<stds.count).map { j in Double(median(vectors.map { CGFloat($0[j]) })) }
        let faceWidth = Double(median(samples.map { CGFloat($0.features.faceWidth) }))
        if distanceCentroids != nil,
           !samples.allSatisfy({ $0.features.faceWidth.isFinite && $0.features.faceWidth > 0 && $0.features.faceWidth <= 1 }) {
            NSLog("HeadWarp: cannot classify invalid face width.")
            return nil
        }
        let scores = centroids.indices.map { i -> Double in
            let level = i < favor.count ? min(max(favor[i], 0), Self.favorFactors.count - 1) : 0
            let centroid = distanceCentroids.map { Self.interpolate($0[i], faceWidth: faceWidth) } ?? centroids[i]
            return distance(v, centroid) * Self.favorFactors[level]
        }
        return scores.indices.min { scores[$0] < scores[$1] }
    }

    private static func interpolate(_ anchors: [DistanceCentroid], faceWidth: Double) -> [Double] {
        if faceWidth <= anchors[0].faceWidth { return anchors[0].centroid }
        for (lower, upper) in zip(anchors, anchors.dropFirst()) where faceWidth <= upper.faceWidth {
            let fraction = (faceWidth - lower.faceWidth) / (upper.faceWidth - lower.faceWidth)
            return zip(lower.centroid, upper.centroid).map { $0 + fraction * ($1 - $0) }
        }
        // Do not extrapolate beyond the distances the user actually calibrated.
        return anchors[anchors.count - 1].centroid
    }

    private func distance(_ a: [Double], _ b: [Double]) -> Double {
        let z = a.indices.map { (a[$0] - b[$0]) / stds[$0] }
        guard let m = invCov else { return z.reduce(0) { $0 + $1 * $1 } }
        return z.indices.reduce(0) { acc, i in acc + z[i] * z.indices.reduce(0) { $0 + m[i][$1] * z[$1] } }
    }

    /// Zones for the current display arrangement, used both to calibrate and to detect a changed setup.
    static func currentZones() -> [(CGRect, String)] {
        zones(for: NSScreen.screens.map(\.quartzFrame), names: NSScreen.screens.map(\.localizedName))
    }

    var matchesCurrentDisplays: Bool { Self.currentZones().map(\.0) == rects }

    // MARK: Persistence

    private static let key = "zoneModel"

    static func load(defaults: UserDefaults = .standard) -> ZoneModel? {
        if let data = defaults.data(forKey: key) { return decode(data) }
        // GazeWarp stored the zones inside its gaze model; keep that calibration.
        struct Legacy: Decodable { var zones: ZoneModel?; var cameraID: String? }
        guard let data = defaults.data(forKey: "gazeModel") else { return nil }
        do {
            let legacy = try JSONDecoder().decode(Legacy.self, from: data)
            guard var model = legacy.zones, model.isValid else {
                NSLog("HeadWarp: legacy calibration has no compatible zone model; recalibrate zones.")
                return nil
            }
            model.cameraID = legacy.cameraID ?? model.cameraID
            model.save(defaults: defaults)
            return model
        } catch {
            NSLog("HeadWarp: could not read legacy zone calibration: %@", error.localizedDescription)
            return nil
        }
    }

    private var isValid: Bool {
        let count = 6
        return !rects.isEmpty && rects.count == names.count && rects.count == centroids.count
            && stds.count == count && stds.allSatisfy { $0.isFinite && $0 > 0 }
            && centroids.allSatisfy { $0.count == count && $0.allSatisfy(\.isFinite) }
            && (invCov.map { $0.count == count && $0.allSatisfy { $0.count == count && $0.allSatisfy(\.isFinite) } } ?? true)
            && (distanceCentroids.map { groups in
                groups.count == rects.count && groups.allSatisfy { anchors in
                    anchors.count >= 2 && anchors.allSatisfy {
                        $0.faceWidth.isFinite && $0.faceWidth > 0 && $0.faceWidth <= 1
                            && $0.centroid.count == count && $0.centroid.allSatisfy(\.isFinite)
                    } && zip(anchors, anchors.dropFirst()).allSatisfy { $0.faceWidth < $1.faceWidth }
                }
            } ?? true)
    }

    private static func decode(_ data: Data) -> ZoneModel? {
        do {
            let model = try JSONDecoder().decode(ZoneModel.self, from: data)
            guard model.isValid else {
                NSLog("HeadWarp: incompatible zone calibration; recalibrate zones.")
                return nil
            }
            return model
        } catch {
            NSLog("HeadWarp: could not read zone calibration: %@", error.localizedDescription)
            return nil
        }
    }

    func save(defaults: UserDefaults = .standard) {
        do {
            defaults.set(try JSONEncoder().encode(self), forKey: Self.key)
        } catch {
            NSLog("HeadWarp: could not save zone calibration: %@", error.localizedDescription)
        }
    }

    private static func invert(_ m: [[Double]]) -> [[Double]]? {
        let n = m.count
        var a = m.enumerated().map { i, row in row + (0..<n).map { $0 == i ? 1.0 : 0.0 } }
        for col in 0..<n {
            guard let p = (col..<n).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[p][col]) > 1e-12 else { return nil }
            a.swapAt(col, p)
            let d = a[col][col]
            a[col] = a[col].map { $0 / d }
            for r in 0..<n where r != col {
                let f = a[r][col]
                a[r] = zip(a[r], a[col]).map { $0 - f * $1 }
            }
        }
        return a.map { Array($0[n...]) }
    }
}

enum WindowFocus {
    /// Finds the frontmost normal window whose center lies in the zone, raises it, and returns its center.
    /// Falls back to the zone center when the zone has no window.
    static func focus(in zone: CGRect) -> CGPoint {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 150, bounds.height > 150,
                  zone.contains(CGPoint(x: bounds.midX, y: bounds.midY)) else { continue }
            raise(pid: pid, bounds: bounds)
            return CGPoint(x: bounds.midX, y: bounds.midY)
        }
        return CGPoint(x: zone.midX, y: zone.midY)
    }

    private static func raise(pid: pid_t, bounds: CGRect) {
        NSRunningApplication(processIdentifier: pid)?.activate()
        // Activating the app brings its last-used window forward; AX raises the specific one we found.
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return }
        for window in windows where frame(of: window).map({ abs($0.minX - bounds.minX) < 2 && abs($0.minY - bounds.minY) < 2 }) == true {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            return
        }
    }

    private static func frame(of window: AXUIElement) -> CGRect? {
        var pos: CFTypeRef?, size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size) == .success else { return nil }
        var p = CGPoint.zero, s = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &p)
        AXValueGetValue(size as! AXValue, .cgSize, &s)
        return CGRect(origin: p, size: s)
    }
}

func median(_ values: [CGFloat]) -> CGFloat {
    let s = values.sorted()
    guard !s.isEmpty else { return 0 }
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}
