import XCTest
import SwiftyJSON
@testable import TripKit

final class DbProviderTests: XCTestCase {
    let provider = DbProvider()
    let oldID = "A=1@O=Kaiserstraße, Neubiberg@X=11666920@Y=48075399@U=80@L=622352@"
    let station: JSON = ["id": "de_station", "name": "Neubiberg, Kaiserstraße",
                         "location": ["lat": 48.07537, "lng": 11.66697]]
    let row: JSON = [
        "line": ["name": "212", "mode": "bus"], "direction": "Putzbrunn",
        "plannedTime": "2026-12-14T07:02:00.000Z", "predictedTime": "2026-12-14T08:04:00+01:00",
        "scheduledPlatform": "2", "platform": "1", "realTime": true, "runId": "imtakt_run_v1:test",
        "alerts": [["header": "Gleiswechsel"]], "tripCancelled": true
    ]

    func testMigrationKeyAndInvalidInput() {
        let key = "A=1@O=Hafen@X=-12345@Y=-98765"
        XCTAssertEqual(DbProvider.legacyStationKey(key + "@L=45@"), key)
        XCTAssertEqual(DbProvider.legacyStationKey("A=1" + key), key)
        for id in ["A=1@O=A@X=0@Y=0", "8000261", "Master:abc", "A=2@O=A@X=1@Y=1", "de_a"] {
            var rejected = false
            provider.resolveLegacyStation(id) { result in
                if case .failure(let error) = result, error as? DbProvider.StationResolutionError == .invalidInput {
                    rejected = true
                }
            }
            XCTAssertTrue(rejected)
        }
    }

    func testPermanentResolutionDoesNotBreakTiesByCountry() throws {
        let legacy = try XCTUnwrap(DbProvider.LegacyStation(oldID))
        let stops = try ["de_1", "at_2"].map {
            try XCTUnwrap(Location(type: .station, id: $0, coord: LocationPoint(lat: 48075370, lon: 11666970),
                                   place: "Neubiberg", name: "Kaiserstraße"))
        }
        XCTAssertEqual(legacy.match(stops)?.id, "de_1")
        XCTAssertThrowsError(try legacy.select(stops, permanent: true))
        XCTAssertEqual(try legacy.select([stops[0]], permanent: true)?.id, "de_1")
    }

    func testPersistentDBNamesAndModes() throws {
        func pick(_ old: String, _ candidates: [Location]) throws -> String? {
            let legacy = try XCTUnwrap(DbProvider.LegacyStation("A=1@O=\(old)@X=11000000@Y=48000000"))
            return try legacy.select(candidates, permanent: true)?.id
        }
        func halt(_ name: String, _ mode: Product, _ place: String? = nil, offset: Int = 0) -> Location {
            Location(type: .station, id: name, coord: LocationPoint(lat: 48000000 + offset, lon: 11000000),
                     place: place, name: name, products: [mode])!
        }
        XCTAssertEqual(try pick("Bahnhof, Teststadt", [halt("Teststadt", .regionalTrain)]), "Teststadt")
        XCTAssertNil(try pick("Bahnhof, Teststadt", [halt("Teststadt", .bus)]))
        XCTAssertEqual(try pick("Bahnhof, Teststadt", [halt("Bf. Teststadt", .bus)]), "Bf. Teststadt")
        XCTAssertEqual(try pick("Teststadt-Hafen", [halt("Hafen", .regionalTrain)]), "Hafen")
        XCTAssertEqual(try pick("Hafen (U), Teststadt", [halt("U Hafen", .bus), halt("Hafen", .subway)]), "Hafen")
        XCTAssertNil(try pick("Hafen (U), Teststadt", [halt("U Hafen", .bus)]))
        XCTAssertEqual(try pick("Hafen (S), Teststadt", [halt("Hafen (Markt)", .suburbanTrain)]), "Hafen (Markt)")
        XCTAssertNil(try pick("Hafen (S), Teststadt", [halt("Hafen (Süd)", .suburbanTrain)]))
        XCTAssertNil(try pick("Hafen (Nord), Teststadt", [halt("Hafen", .bus)]))
        XCTAssertEqual(try pick("Kirche, Dorf (Kreis Teststadt)", [halt("Kirche", .bus, "Dorf")]), "Kirche")
        XCTAssertEqual(try pick("Riemerling Theodor-Heuss-Straße, Hohenbrunn",
                                [halt("Th.-Heuss-Str.", .bus, "Riemerling")]), "Th.-Heuss-Str.")
        XCTAssertNil(try pick("Hafen (U), Teststadt", [halt("Hafen", .subway, offset: 2500)]))
        XCTAssertThrowsError(try pick("Hafen (U), Teststadt", [halt("Hafen (Tor)", .subway), halt("Hafen (Markt)", .subway)]))
    }

    func testStationIDFromResponseWithoutUnderscore() throws {
        var item = station
        item["stationId"].string = "stop-4711"
        guard case .success(let boards) = try provider.board(["station": item, "departures": []], id: "stop-4711", limit: 1) else {
            return XCTFail()
        }
        XCTAssertEqual(boards.first?.stopLocation.id, "stop-4711")
    }

    func testBoardAndSavedContext() throws {
        let data: JSON = ["station": station, "departures": [row]]
        guard case .success(let boards) = try provider.board(data, id: oldID, limit: 25) else { return XCTFail() }
        XCTAssertEqual(boards.first?.stopLocation.id, oldID)
        XCTAssertEqual(boards.first?.stopLocation.name, "Kaiserstraße")
        XCTAssertEqual(boards.first?.stopLocation.place, "Neubiberg")
        let item = try XCTUnwrap(boards.first?.departures.first)
        XCTAssertEqual(item.line.product, .bus)
        XCTAssertEqual(item.destination?.name, "Putzbrunn")
        XCTAssertEqual(item.time.timeIntervalSince(item.plannedTime), 120)
        XCTAssertEqual(item.plannedPlatform, "2")
        XCTAssertEqual(item.platform, "1")
        XCTAssertEqual(item.message, "Gleiswechsel")
        XCTAssertTrue(item.cancelled)
        let context = try XCTUnwrap(item.journeyContext as? DbJourneyContext)
        let archive = try NSKeyedArchiver.archivedData(withRootObject: context, requiringSecureCoding: true)
        let decoded = try NSKeyedUnarchiver.unarchivedObject(ofClass: DbJourneyContext.self, from: archive)
        XCTAssertEqual(decoded?.journeyId, "imtakt_run_v1:test")
    }

    func testLegacyStationMustMatch() throws {
        var other = station
        other["location","lat"].double = 52.5
        let data: JSON = ["station": other, "departures": [row]]
        guard case .invalidStation = try provider.board(data, id: oldID, limit: 25) else { return XCTFail() }
        _ = provider.queryDepartures(stationId: "8000261", departures: true, time: nil, maxDepartures: 0, equivs: false) { req, result in
            XCTAssertNil(req.postPayload)
            guard case .invalidStation = result else { return XCTFail() }
        }
    }

    func testSplitWithoutSpaceAndKeepUnqualifiedName() throws {
        var source = station
        source["name"].string = "Neubiberg,Brunhildenstr."
        let data: JSON = ["station": source, "departures": [row]]
        guard case .success(let boards) = try provider.board(data, id: "de_station", limit: 5) else { return XCTFail() }
        XCTAssertEqual(boards.first?.stopLocation.name, "Brunhildenstr.")
        XCTAssertEqual(boards.first?.stopLocation.place, "Neubiberg")
        source["name"].string = "München Hbf"
        let rail: JSON = ["station": source, "departures": [row]]
        guard case .success(let trains) = try provider.board(rail, id: "de_station", limit: 5) else { return XCTFail() }
        XCTAssertEqual(trains.first?.stopLocation.name, "München Hbf")
        XCTAssertNil(trains.first?.stopLocation.place)
    }

    func testResolveAmbiguousAndAbbreviatedStops() throws {
        let legacy = try XCTUnwrap(DbProvider.LegacyStation("A=1@O=Kaiserstr., Neubiberg@X=11666920@Y=48075399"))
        let coord = LocationPoint(lat: 48075370, lon: 11666973)
        let stop = try XCTUnwrap(Location(type: .station, id: "de_1", coord: coord, place: "Neubiberg", name: "Kaiserstraße"))
        let other = try XCTUnwrap(Location(type: .station, id: "de_2", coord: coord, place: "Neubiberg", name: "Rathaus"))
        let duplicate = try XCTUnwrap(Location(type: .station, id: "de_3", coord: coord, place: "Neubiberg", name: "Kaiserstraße"))
        XCTAssertEqual(legacy.match([other, stop])?.id, stop.id)
        XCTAssertNil(legacy.match([stop, duplicate]))
        XCTAssertNil(legacy.match([other]))
        let short = try XCTUnwrap(Location(type: .station, id: "de_4", coord: coord, place: nil, name: "Kaiserstraße"))
        XCTAssertEqual(legacy.match([short])?.id, short.id)
    }

    func testMissingContextAndTimetableOnly() throws {
        var invalid = row
        invalid["runId"] = .null
        var valid = row
        valid["realTime"].bool = false
        let data: JSON = ["station": station, "departures": [invalid, valid]]
        guard case .success(let boards) = try provider.board(data, id: "de_station", limit: 5) else { return XCTFail() }
        let items = boards.flatMap(\.departures)
        XCTAssertEqual(items.count, 1)
        XCTAssertNil(items.first?.predictedTime)
        XCTAssertNotNil(items.first?.journeyContext)
        XCTAssertThrowsError(try provider.board(["station": station], id: "de_station", limit: 5))
    }

    func testRepeatedStopIsNotDropped() throws {
        var second = row
        second["plannedTime"].string = "2026-12-14T07:12:00Z"
        let data: JSON = ["station": station, "departures": [row, second]]
        guard case .success(let boards) = try provider.board(data, id: "de_station", limit: 5) else { return XCTFail() }
        XCTAssertEqual(boards.first?.departures.count, 2)
    }

    func testLegacyContextsAreNotSentToImTakt() {
        let detail = provider.queryJourneyDetail(context: DbJourneyContext(journeyId: "legacy-id")) { _, result in
            guard case .invalidId = result else { return XCTFail() }
        }
        let refresh = provider.refreshTrip(context: DbRefreshTripContext(contextRecon: "legacy")) { _, result in
            guard case .sessionExpired = result else { return XCTFail() }
        }
        XCTAssertNil(detail.task)
        XCTAssertNil(refresh.task)
    }

    func testEstimatedFormationIsNotPresentedAsVehicleData() {
        let typical: JSON = ["formation": ["source": "typical"], "risEnabled": true,
                             "coaches": [["lengthM": 16.0]], "source": "profile_default"]
        guard case .invalidId = provider.formation(typical) else { return XCTFail() }
    }
}
