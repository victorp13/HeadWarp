import XCTest
@testable import HeadWarp

final class HeadWarpTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults, UserDefaults, String, String) throws -> Void) rethrows {
        let name = "HeadWarpTests.\(UUID().uuidString)"
        let legacyName = "\(name).legacy"
        let defaults = UserDefaults(suiteName: name)!
        let legacy = UserDefaults(suiteName: legacyName)!
        defer {
            defaults.removePersistentDomain(forName: name)
            legacy.removePersistentDomain(forName: legacyName)
        }
        try body(defaults, legacy, legacyName, name)
    }

    private func model(cameraID: String? = "camera") -> ZoneModel {
        ZoneModel(
            rects: [CGRect(x: 0, y: 0, width: 800, height: 600),
                    CGRect(x: 0, y: 600, width: 800, height: 600)],
            names: ["Monitor", "Laptop"],
            centroids: [[0, 0, 0, 0, 0.5, 0.5], [0, 0, 0, -0.2, 0.5, 0.5]],
            stds: Array(repeating: 1, count: 6),
            cameraID: cameraID
        )
    }

    private func distanceFeatures(zone: Int, width: Double, jitter: Double = 0) -> FaceFeatures {
        FaceFeatures(pupilX: 0, pupilY: 0, yaw: Double(zone) * 0.2 - 0.1 + 10 * (width - 0.2) + jitter,
                     pitch: 0, faceX: 0.5, faceY: 0.5, faceWidth: width)
    }

    private func distanceRounds(widths: [Double] = [0.2, 0.25, 0.15]) -> [[[FaceFeatures]]] {
        widths.map { width in
            (0..<2).map { zone in
                (0..<12).map { index in
                    distanceFeatures(zone: zone, width: width, jitter: (Double(index) - 5.5) * 0.001)
                }
            }
        }
    }

    private var testZones: [(CGRect, String)] { Array(zip(model().rects, model().names)) }

    func testMigrationPreservesSettingsAndExistingDestinationValues() throws {
        try withDefaults { defaults, legacy, legacyName, destinationName in
            let data = try JSONEncoder().encode(model())
            legacy.set("old-camera", forKey: "cameraID")
            legacy.set(false, forKey: "enabled")
            legacy.set("key", forKey: "triggerKind")
            legacy.set(49, forKey: "triggerButton")
            legacy.set(256, forKey: "triggerModifiers")
            legacy.set("Custom trigger", forKey: "triggerLabel")
            legacy.set(2, forKey: "zoneFavor.Laptop")
            legacy.set(data, forKey: "zoneModel")
            legacy.set(false, forKey: "zoneMode")
            defaults.set("new-camera", forKey: "cameraID")

            defaults.register(defaults: ["triggerButton": 2, "enabled": true])
            AppDelegate.migrateGazeWarpSettings(defaults: defaults, legacyDomain: legacyName,
                                               destinationDomain: destinationName)
            defaults.register(defaults: ["triggerButton": 2, "enabled": true])

            XCTAssertEqual(defaults.string(forKey: "cameraID"), "new-camera")
            XCTAssertFalse(defaults.bool(forKey: "enabled"))
            XCTAssertEqual(defaults.integer(forKey: "zoneFavor.Laptop"), 2)
            XCTAssertEqual(defaults.data(forKey: "zoneModel"), data)
            XCTAssertNil(defaults.object(forKey: "zoneMode"))
            XCTAssertEqual(TriggerSpec.load(defaults: defaults),
                           TriggerSpec(kind: .key, code: 49, modifiers: 256, label: "Custom trigger"))
            XCTAssertEqual(legacy.string(forKey: "cameraID"), "old-camera")
            XCTAssertEqual(legacy.data(forKey: "zoneModel"), data)

            legacy.set(3, forKey: "zoneFavor.Laptop")
            AppDelegate.migrateGazeWarpSettings(defaults: defaults, legacyDomain: legacyName,
                                               destinationDomain: destinationName)
            XCTAssertEqual(defaults.integer(forKey: "zoneFavor.Laptop"), 2)
        }
    }

    func testFreshDefaultsUseMiddleMouseTrigger() {
        withDefaults { defaults, _, legacyName, destinationName in
            AppDelegate.migrateGazeWarpSettings(defaults: defaults, legacyDomain: legacyName,
                                               destinationDomain: destinationName)
            defaults.register(defaults: ["triggerButton": 2, "enabled": true])
            XCTAssertEqual(TriggerSpec.load(defaults: defaults),
                           TriggerSpec(kind: .mouse, code: 2, modifiers: 0, label: "Mouse button 3"))
        }
    }

    func testEmbeddedLegacyZonesMigrateWithoutDeletingOriginal() throws {
        struct Legacy: Encodable {
            let zones: ZoneModel
            let cameraID: String
        }
        try withDefaults { defaults, legacy, legacyName, destinationName in
            let data = try JSONEncoder().encode(Legacy(zones: model(cameraID: nil), cameraID: "legacy-camera"))
            legacy.set(data, forKey: "gazeModel")
            AppDelegate.migrateGazeWarpSettings(defaults: defaults, legacyDomain: legacyName,
                                               destinationDomain: destinationName)
            let loaded = try XCTUnwrap(ZoneModel.load(defaults: defaults))
            XCTAssertEqual(loaded.cameraID, "legacy-camera")
            XCTAssertEqual(loaded.centroids, model().centroids)
            XCTAssertEqual(ZoneModel.load(defaults: defaults)?.rects, model().rects)
            XCTAssertNotNil(defaults.data(forKey: "zoneModel"))
            XCTAssertEqual(defaults.data(forKey: "gazeModel"), data)
            XCTAssertEqual(legacy.data(forKey: "gazeModel"), data)
        }
    }

    func testOlderStandaloneCalibrationWithoutCovarianceStillLoads() throws {
        try withDefaults { defaults, _, _, _ in
            model().save(defaults: defaults)
            let loaded = try XCTUnwrap(ZoneModel.load(defaults: defaults))
            XCTAssertNil(loaded.invCov)
            XCTAssertNil(loaded.distanceCentroids)
            XCTAssertEqual(loaded.cameraID, "camera")
            XCTAssertEqual(loaded.centroids, model().centroids)
            for width in [0.15, 0.2, 0.25] {
                let glance = FaceSample(
                    features: FaceFeatures(pupilX: 0, pupilY: -0.18, yaw: 0, pitch: 0,
                                           faceX: 0.5, faceY: 0.5, faceWidth: width), time: 0
                )
                XCTAssertEqual(loaded.classify([glance]), 1)
            }
        }
    }

    func testStandaloneLDACalibrationRetainsCovarianceAndPredictions() throws {
        try withDefaults { defaults, _, _, _ in
            var original = model()
            original.invCov = (0..<6).map { row in
                (0..<6).map { column in row == column ? 1.0 : 0.0 }
            }
            original.save(defaults: defaults)
            let loaded = try XCTUnwrap(ZoneModel.load(defaults: defaults))
            let glance = FaceSample(
                features: FaceFeatures(pupilX: 0, pupilY: -0.18, yaw: 0, pitch: 0,
                                       faceX: 0.5, faceY: 0.5, faceWidth: 0.2),
                time: 0
            )
            XCTAssertEqual(loaded.invCov, original.invCov)
            XCTAssertEqual(loaded.classify([glance]), 1)
        }
    }

    func testSubtleDownwardGlanceSelectsLaptopWithoutHeadMovement() {
        func sample(pupilY: Double) -> FaceSample {
            FaceSample(features: FaceFeatures(pupilX: 0, pupilY: pupilY, yaw: 0, pitch: 0,
                                             faceX: 0.5, faceY: 0.5, faceWidth: 0.2), time: 0)
        }
        let model = model()
        XCTAssertEqual(model.classify([sample(pupilY: 0)]), 0)
        XCTAssertEqual(model.classify([sample(pupilY: -0.18)]), 1)
        XCTAssertNil(model.classify([]))
        XCTAssertEqual(model.classify([sample(pupilY: -0.09)]), 0)
        XCTAssertEqual(model.classify([sample(pupilY: -0.09)], favor: [0, 3]), 1)
    }

    func testInvalidSavedDimensionsRequireRecalibrationWithoutDeletingData() throws {
        try withDefaults { defaults, _, _, _ in
            var invalid = model()
            invalid.stds = [1, 1]
            let data = try JSONEncoder().encode(invalid)
            defaults.set(data, forKey: "zoneModel")
            XCTAssertNil(ZoneModel.load(defaults: defaults))
            XCTAssertEqual(defaults.data(forKey: "zoneModel"), data)
        }
    }

    func testDistanceCalibrationSeparatesZonesThatAnAverageConfuses() throws {
        let calibrated = try ZoneModel.fit(rounds: distanceRounds(), zones: testZones)
        var averaged = calibrated
        averaged.distanceCentroids = nil

        let nearMonitor = FaceSample(features: distanceFeatures(zone: 0, width: 0.25), time: 0)
        let farLaptop = FaceSample(features: distanceFeatures(zone: 1, width: 0.15), time: 0)
        XCTAssertEqual(averaged.classify([nearMonitor]), 1)
        XCTAssertEqual(averaged.classify([farLaptop]), 0)

        for width in [0.15, 0.175, 0.2, 0.225, 0.25] {
            for zone in 0..<2 {
                let sample = FaceSample(features: distanceFeatures(zone: zone, width: width), time: 0)
                XCTAssertEqual(calibrated.classify([sample]), zone, "Zone \(zone), face width \(width)")
            }
        }
    }

    func testDistanceCalibrationClampsOutsideLearnedRange() throws {
        let calibrated = try ZoneModel.fit(rounds: distanceRounds(), zones: testZones)
        var farther = distanceFeatures(zone: 0, width: 0.15)
        farther.faceWidth = 0.1
        var closer = distanceFeatures(zone: 1, width: 0.25)
        closer.faceWidth = 0.3
        XCTAssertEqual(calibrated.classify([FaceSample(features: farther, time: 0)]), 0)
        XCTAssertEqual(calibrated.classify([FaceSample(features: closer, time: 0)]), 1)
    }

    func testDistanceCalibrationPersistsProfilesAndPredictions() throws {
        try withDefaults { defaults, _, _, _ in
            var original = try ZoneModel.fit(rounds: distanceRounds(), zones: testZones)
            original.cameraID = "distance-camera"
            original.save(defaults: defaults)
            let loaded = try XCTUnwrap(ZoneModel.load(defaults: defaults))
            XCTAssertEqual(loaded.cameraID, original.cameraID)
            XCTAssertEqual(loaded.distanceCentroids?.map { $0.map(\.faceWidth) },
                           original.distanceCentroids?.map { $0.map(\.faceWidth) })
            for width in [0.15, 0.225, 0.25] {
                for zone in 0..<2 {
                    let sample = FaceSample(features: distanceFeatures(zone: zone, width: width), time: 0)
                    XCTAssertEqual(loaded.classify([sample]), zone)
                }
            }
        }
    }

    func testDistanceCalibrationRejectsIndistinctPositionsAndMissingSamples() {
        XCTAssertThrowsError(try ZoneModel.fit(rounds: distanceRounds(widths: [0.2, 0.204, 0.196]), zones: testZones)) {
            XCTAssertEqual($0 as? ZoneModel.CalibrationError, .indistinctDistances)
        }
        var missing = distanceRounds()
        missing[1][1] = Array(missing[1][1].prefix(9))
        XCTAssertThrowsError(try ZoneModel.fit(rounds: missing, zones: testZones)) {
            XCTAssertEqual($0 as? ZoneModel.CalibrationError, .insufficientSamples)
        }
    }

    func testDistanceCalibrationRejectsInvalidWidths() throws {
        var rounds = distanceRounds()
        rounds[0][0][0].faceWidth = .nan
        XCTAssertThrowsError(try ZoneModel.fit(rounds: rounds, zones: testZones)) {
            XCTAssertEqual($0 as? ZoneModel.CalibrationError, .invalidMeasurements)
        }
        let calibrated = try ZoneModel.fit(rounds: distanceRounds(), zones: testZones)
        var invalid = distanceFeatures(zone: 0, width: 0.2)
        invalid.faceWidth = 0
        XCTAssertNil(calibrated.classify([FaceSample(features: invalid, time: 0)]))
    }

    func testMalformedSavedDistanceProfilesPreserveOriginalData() throws {
        try withDefaults { defaults, _, _, _ in
            var invalid = try ZoneModel.fit(rounds: distanceRounds(), zones: testZones)
            invalid.distanceCentroids?[0][1].faceWidth = 0.15
            let data = try JSONEncoder().encode(invalid)
            defaults.set(data, forKey: "zoneModel")
            XCTAssertNil(ZoneModel.load(defaults: defaults))
            XCTAssertEqual(defaults.data(forKey: "zoneModel"), data)
        }
    }
}
