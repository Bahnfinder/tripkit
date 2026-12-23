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
        // The same stop listed by two feeds is one stop. Prefer the German record.
        XCTAssertEqual(legacy.match(stops)?.id, "de_1")
        XCTAssertEqual(try legacy.select(stops, permanent: true)?.id, "de_1")
        XCTAssertEqual(try legacy.select(stops.reversed(), permanent: true)?.id, "de_1")
        let other = try XCTUnwrap(Location(type: .station, id: "de_0", coord: LocationPoint(lat: 48075370, lon: 11666970),
                                           place: "Neubiberg", name: "Kaiserstraße Nord"))
        XCTAssertEqual(try legacy.select([other, stops[1]], permanent: true)?.id, "at_2")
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
        // The same name may be a few hundred metres off (relocated entrance), but not in another district.
        XCTAssertEqual(try pick("Hafen (U), Teststadt", [halt("Hafen", .subway, offset: 2500)]), "Hafen")
        XCTAssertNil(try pick("Hafen (U), Teststadt", [halt("Hafen", .subway, offset: 6000)]))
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
        // Both street sides of one stop: one deterministic ID, the board merges the other side.
        XCTAssertEqual(legacy.match([duplicate, stop])?.id, stop.id)
        XCTAssertNil(legacy.match([other]))
        let short = try XCTUnwrap(Location(type: .station, id: "de_4", coord: coord, place: nil, name: "Kaiserstraße"))
        XCTAssertEqual(legacy.match([short])?.id, short.id)
    }

    private func stop(_ name: String, id: String? = nil, north metres: Double = 0, east: Double = 0,
                      lat: Int = 48000000, lon: Int = 11000000, _ modes: [Product] = [.bus]) -> Location {
        let point = LocationPoint(lat: lat + Int((metres / 0.1112).rounded()), lon: lon + Int((east / 0.0744).rounded()))
        let parts = name.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        return Location(type: .station, id: id ?? "de_" + name, coord: point, place: parts.count == 2 ? parts[0] : nil,
                        name: parts.count == 2 ? parts[1] : name, products: modes)!
    }

    private func pick(_ old: String, _ candidates: [Location], nearest: Bool = false) throws -> String? {
        let legacy = try XCTUnwrap(DbProvider.LegacyStation("A=1@O=\(old)@X=11000000@Y=48000000"))
        let match = try legacy.select(candidates, permanent: true) ?? (nearest ? legacy.nearest(candidates) : nil)
        return match?.getUniqueLongName()
    }

    func testStreetSidesAreOneStop() throws {
        let sides = ["de_c", "de_a", "de_b"].enumerated().map { stop("Kantstraße", id: $0.element, north: Double($0.offset) * 12) }
        let groups = DbProvider.LegacyStation.group(sides + [stop("Fichtestraße", north: 140)])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups[0].representative.id, "de_a")
        XCTAssertEqual(groups[0].members.count, 3)
        let legacy = try XCTUnwrap(DbProvider.LegacyStation("A=1@O=Kantstraße, Hamburg@X=11000000@Y=48000000"))
        XCTAssertEqual(try legacy.select(sides, permanent: true)?.id, "de_a")
        // Same name, different place: not merged.
        XCTAssertEqual(DbProvider.LegacyStation.group([sides[0], stop("Kantstraße", north: 900)]).count, 2)
        // Rail duplicates: the record with most modes (the central station) represents the stop.
        let hbf = [stop("S+U Berlin Hauptbahnhof", id: "de_rail", [.regionalTrain, .bus]),
                   stop("S+U Berlin Hauptbahnhof", id: "de_z", north: 7, [.regionalTrain, .subway, .tram, .bus])]
        XCTAssertEqual(try pick("Berlin Hbf (tief)", hbf), "S+U Berlin Hauptbahnhof")
        XCTAssertEqual(try DbProvider.LegacyStation("A=1@O=Berlin Hbf@X=11000000@Y=48000000")?.select(hbf, permanent: true)?.id, "de_z")
    }

    func testRenamedAbbreviatedAndRelocatedStops() throws {
        XCTAssertEqual(try pick("Travemünde Skand.kai", [stop("Lübeck-Travemünde Skandinavienkai", [.regionalTrain]),
                                                         stop("Lübeck-Travemünde Skandinavienkai Bahnhof", north: 11)]),
                       "Lübeck-Travemünde Skandinavienkai")
        XCTAssertEqual(try pick("A.-Bebel-Str., Schönberg (Meckl)", [stop("Schönberg (Mecklenburg) August-Bebel-Straße", north: 50),
                                                                     stop("Schönberg Gymnasium Garagen", north: 266)]),
                       "Schönberg (Mecklenburg) August-Bebel-Straße")
        XCTAssertEqual(try pick("Bismarckstraße, Lamspringe", [stop("Lamspringe/Bismacrkstraße", north: 57)]), "Lamspringe/Bismacrkstraße")
        XCTAssertEqual(try pick("Göttingen Busbf", [stop("Göttingen Bahnhof/ZOB", north: 40), stop("Göttingen", north: 134, [.regionalTrain])]),
                       "Göttingen Bahnhof/ZOB")
        XCTAssertEqual(try pick("Meckelfeld Dirksenweg/Helbachhaus, Seevetal", [stop("Meckelfeld, Helbach-Haus", north: 2)]),
                       "Helbach-Haus, Meckelfeld")
        XCTAssertEqual(try pick("Petershausen(Obb)", [stop("Petershausen", north: 13, [.regionalTrain, .bus]),
                                                      stop("Petershausen (S) West", north: 66)]), "Petershausen")
        // Only the town in the candidate: never a word match, at most the single stop at the position.
        XCTAssertNil(try pick("Ortsmitte, Grasbrunn", [stop("Grasbrunn", north: 7), stop("Grasbrunn, Kirchplatz", north: 114)]))
        XCTAssertEqual(try pick("Ortsmitte, Grasbrunn", [stop("Grasbrunn", north: 7), stop("Grasbrunn, Kirchplatz", north: 114)],
                                nearest: true), "Grasbrunn")
        XCTAssertNil(try pick("Hafen (Nord), Teststadt", [stop("Hafen", north: 3)]))
        // Word containment only right at the saved position.
        XCTAssertNil(try pick("Burweg Burgstall, Reinbek", [stop("Reinbek, Burgstall", north: 90)]))
        XCTAssertEqual(try pick("Burweg Burgstall, Reinbek", [stop("Reinbek, Burgstall", north: 3)]), "Burgstall, Reinbek")
        // The full name a little further away, but never a different stop closer by.
        XCTAssertEqual(try pick("Am Brink, Alt Mölln", [stop("Alt Mölln, Am Brook", north: 197), stop("Alt Mölln, Am Brink", east: 210)]),
                       "Am Brink, Alt Mölln")
        XCTAssertEqual(try pick("Wandsbek Markt (U), Hamburg", [stop("U Wandsbek Markt", north: 83), stop("Wandsbek Markt", north: 257, [.subway])]),
                       "Wandsbek Markt")
        XCTAssertNil(try pick("Wandsbek Markt (U), Hamburg", [stop("Wandsbek Markt", north: 700, [.subway])]))
        // Vendo platform areas belong to the station. The migration key keeps the original name.
        XCTAssertEqual(try pick("München Hbf Gl.5-10", [stop("Holzkirchner Bahnhof", north: 114, [.tram]),
                                                        stop("München Hbf", north: 357, [.regionalTrain, .bus])]), "München Hbf")
        XCTAssertEqual(DbProvider.legacyStationKey("A=1@O=München Hbf Gl.5-10@X=1@Y=2@L=8098261@"), "A=1@O=München Hbf Gl.5-10@X=1@Y=2")
        // Bus side of an S+U station keeps its own stop, a qualifier only falls back to the station name.
        XCTAssertEqual(try pick("Berliner Tor (Beim Strohhause) (S+U), Hamburg",
                                [stop("Berliner Tor", north: 5, [.suburbanTrain, .subway]), stop("U S Berliner Tor (Beim Strohhause)", north: 14)]),
                       "U S Berliner Tor (Beim Strohhause)")
        XCTAssertEqual(try pick("Wandsbeker Chaussee (Hammer Straße) (S+U), Hamburg",
                                [stop("U S Wandsbeker Chaussee", north: 117), stop("Hammer Straße", north: 129),
                                 stop("Wandsbeker Chaussee", north: 192, [.suburbanTrain, .subway])]),
                       "U S Wandsbeker Chaussee")
    }

    func testRenamedStopAtTheSavedPositionAndCityStations() throws {
        XCTAssertEqual(try pick("Hittfeld IGS, Seevetal", [stop("Hittfeld, Realschule", north: 1), stop("Hittfeld, Schulzentrum", north: 226)],
                                nearest: true), "Realschule, Hittfeld")
        XCTAssertEqual(try pick("Harmsdorfer Kreuz, Ratzeburg", [stop("Ratzeburg, Gewerbegebiet Nord", north: 80),
                                                                 stop("Harmsdorf, Dorfstraße", north: 559)], nearest: true),
                       "Gewerbegebiet Nord, Ratzeburg")
        // Another stop nearby: the old one may be either of them.
        XCTAssertNil(try pick("Hamburg-Wandsbek", [stop("Bahngärten", north: 97), stop("Josephstraße", north: 308)], nearest: true))
        XCTAssertNil(try pick("Oberhafenbrücke, Hamburg", [stop("Ericusspitze", north: 230)], nearest: true))
        // Vendo meta stations stand for the city: use its main station, never a stop near the centre.
        let city = try XCTUnwrap(DbProvider.LegacyStation("A=1@O=MÜNCHEN@X=11000000@Y=48000000"))
        XCTAssertEqual(city.hub, "München Hbf")
        XCTAssertEqual(city.searchName, "München Hbf")
        XCTAssertNil(city.nearest([stop("Viktualienmarkt", north: 44)]))
        XCTAssertEqual(try city.select([stop("München Hbf", north: 1317, [.regionalTrain, .bus]), stop("Marienplatz", north: 226)],
                                       permanent: true)?.name, "München Hbf")
        XCTAssertNil(DbProvider.LegacyStation("A=1@O=Ulm Hbf@X=11000000@Y=48000000")?.hub)
        XCTAssertNil(DbProvider.LegacyStation("A=1@O=ZOB, Ulm@X=11000000@Y=48000000")?.hub)
    }

    func testBoardMergesStreetSidesInTimeOrder() throws {
        func departure(_ time: String, _ run: String) -> JSON {
            var item = row
            item["plannedTime"].string = time
            item["runId"].string = "imtakt_run_v1:" + run
            return item
        }
        var side = station
        side["id"].string = "de_side"
        side["location","lat"].double = 48.07550
        let main: JSON = ["station": station, "departures": [departure("2026-12-14T07:02:00Z", "a"), departure("2026-12-14T07:40:00Z", "b")]]
        let other: JSON = ["station": side, "departures": [departure("2026-12-14T06:50:00Z", "c"), departure("2026-12-14T07:02:00Z", "a"),
                                                           departure("2026-12-14T07:20:00Z", "d")]]
        guard case .success(let boards) = try provider.board(main, id: "de_station", limit: 10, resolvedID: "de_station", siblings: [other]) else {
            return XCTFail()
        }
        let runs = try XCTUnwrap(boards.first?.departures).map { ($0.journeyContext as? DbJourneyContext)?.journeyId ?? "" }
        XCTAssertEqual(runs, ["c", "a", "d", "b"].map { "imtakt_run_v1:" + $0 })
        XCTAssertEqual(boards.first?.stopLocation.id, "de_station")
        // A full side ends at 07:20. Later rows of the other side would leave a gap.
        guard case .success(let limited) = try provider.board(main, id: "de_station", limit: 3, resolvedID: "de_station", siblings: [other]) else {
            return XCTFail()
        }
        XCTAssertEqual(limited.first?.departures.last?.plannedTime, ISO8601DateFormatter().date(from: "2026-12-14T07:20:00Z"))
        XCTAssertEqual(limited.first?.departures.count, 3)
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
