import XCTest
@testable import TripKit

/// Live integration checks against ImTakt. The historic DB fixtures use an unrelated schema.
@available(macOS 12, *)
final class DbProviderTests: XCTestCase {
    let provider = DbProvider()

    func testCanonicalStationAndCompatibilityAlias() async throws {
        let db = DbProvider()
        let old = "A=1@O=Kaiserstraße, Neubiberg@X=11666920@Y=48075399@L=622352@"
        let station: Location = try await withCheckedThrowingContinuation { continuation in
            db.resolveLegacyStation(old) { continuation.resume(with: $0) }
        }
        XCTAssertEqual(station.name, "Kaiserstraße")
        XCTAssertEqual(station.place, "Neubiberg")
        XCTAssertNotEqual(try XCTUnwrap(station.id), old)
        let (_, result) = await db.suggestLocations(constraint: old, types: [.station])
        guard case .success(let hits) = result else { return XCTFail() }
        XCTAssertEqual(hits.first?.location.id, old)
    }

    func testSearchBoardAndRun() async throws {
        let (_, found) = await provider.suggestLocations(constraint: "Neubiberg", types: [.station])
        guard case .success(let suggestions) = found else { return XCTFail("Search: \(found)") }
        let kaiser = try XCTUnwrap(suggestions.first { $0.location.name == "Kaiserstraße" && $0.location.place == "Neubiberg" }?.location)
        let id = try XCTUnwrap(kaiser.id)
        let (_, nearby) = await provider.queryNearbyLocations(location: Location(lat: 48075370, lon: 11666973),
                                                               maxDistance: 500, maxLocations: 70)
        guard case .success(let stops) = nearby else { return XCTFail("Nearby: \(nearby)") }
        XCTAssertTrue(stops.contains { $0.id == id })
        print("IMTAKT stations", suggestions.count, "nearby", stops.count)
        let morning = try nextMorning()
        let old = "A=1@O=Kaiserstraße, Neubiberg@X=11666920@Y=48075399@U=80@L=622352@"
        for key in [id, old] {
            let (request, result) = await provider.queryDepartures(stationId: key, time: morning, maxDepartures: 25)
            XCTAssertEqual(request.urlBuilder.build()?.host, "api.imtakt.dev")
            XCTAssertTrue(request.containsPrivateLocation)
            guard case .success(let boards) = result else { return XCTFail("Board: \(result)") }
            XCTAssertEqual(boards.first?.stopLocation.id, key)
            XCTAssertEqual(boards.first?.stopLocation.name, "Kaiserstraße")
            XCTAssertEqual(boards.first?.stopLocation.place, "Neubiberg")
            let rows = try XCTUnwrap(boards.first?.departures)
            XCTAssertTrue(rows.allSatisfy { $0.journeyContext != nil })
            print("IMTAKT departures",rows.count)
            let context = try XCTUnwrap(rows.first?.journeyContext)
            let (_, detail) = await provider.queryJourneyDetail(context: context)
            guard case .success(_, let leg) = detail else { return XCTFail("Detail: \(detail)") }
            let selected = try XCTUnwrap(([leg.departure,leg.arrival] + leg.intermediateStops.map(\.location)).first { $0.id == key })
            XCTAssertEqual(selected.name, "Kaiserstraße")
            XCTAssertEqual(selected.place, "Neubiberg")
            XCTAssertGreaterThan(leg.path.count, 1)
            print("IMTAKT run",leg.line.label ?? "",leg.intermediateStops.count,"intermediate stops",leg.path.count,"points")
        }
        let (_, arrival) = await provider.queryDepartures(stationId: id, departures: false, time: morning, maxDepartures: 5)
        guard case .success(let arrivals) = arrival else { return XCTFail("Arrivals: \(arrival)") }
        XCTAssertFalse(arrivals.flatMap(\.departures).isEmpty)
    }

    func testStreetSidesShareOneEntryAndBoard() async throws {
        // ImTakt lists each side of this Hamburg bus stop as a station of its own.
        let (_, found) = await provider.suggestLocations(constraint: "HBF/Steintordamm, Hamburg", types: [.station])
        guard case .success(let suggestions) = found else { return XCTFail("Search: \(found)") }
        let entries = suggestions.filter { $0.location.name == "HBF/Steintordamm" }
        XCTAssertEqual(entries.count, 1)
        let id = try XCTUnwrap(entries.first?.location.id)
        let (_, result) = await provider.queryDepartures(stationId: id, time: try nextMorning(), maxDepartures: 40)
        guard case .success(let boards) = result else { return XCTFail("Board: \(result)") }
        let rows = try XCTUnwrap(boards.first?.departures)
        XCTAssertEqual(boards.first?.stopLocation.id, id)
        XCTAssertEqual(rows.map(\.plannedTime), rows.map(\.plannedTime).sorted())
        // Both directions of the line pass this stop, one on each side.
        let directions = Set(rows.filter { $0.line.label == "5" }.compactMap(\.destination?.name))
        print("IMTAKT street sides", rows.count, "line 5 directions", directions.sorted())
        XCTAssertGreaterThan(directions.count, 1)
    }

    func testSavedFavouriteAndTripHistory() async throws {
        let origin = "A=1@O=Kaiserstrasse, Neubiberg@X=11666920@Y=48075399"
        let destination = "A=1@O=München Hbf@X=11558335@Y=48140232@U=80@L=8000261@"
        let (_, found) = await provider.suggestLocations(constraint: origin, types: [.station])
        guard case .success(let hits) = found else { return XCTFail("Favourite lookup failed") }
        XCTAssertEqual(hits.first?.location.id, origin)
        XCTAssertEqual(hits.first?.location.name, "Kaiserstraße")
        XCTAssertEqual(hits.first?.location.place, "Neubiberg")
        let (request, result) = await provider.queryTrips(from: Location(id: origin), via: nil,
                                                         to: Location(id: destination), date: try nextMorning())
        let data = try XCTUnwrap(request.postPayload?.data(using: .utf8))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["from", "to"] {
            let point = try XCTUnwrap(body[key] as? [String: String])
            XCTAssertTrue(point["stopId"]?.hasPrefix("de_") == true)
        }
        guard case .success(_, _, _, _, let trips, _) = result else { return XCTFail("Trip history failed") }
        XCTAssertFalse(trips.isEmpty)
    }

    func testPlanAndRefresh() async throws {
        let morning = try nextMorning()
        let (_, result) = await provider.queryTrips(from: Location(anyName: "Neubiberg, Kaiserstraße"),
                                                     via: Location(anyName: "Neuperlach Süd"),
                                                     to: Location(anyName: "München Hbf"), date: morning)
        guard case .success(let context, _, _, _, let trips, _) = result else { return XCTFail("Plan: \(result)") }
        let first = try XCTUnwrap(trips.first)
        XCTAssertFalse(first.legs.isEmpty)
        print("IMTAKT journeys",trips.count, "legs",first.legs.count)
        let refresh = try XCTUnwrap(first.refreshContext)
        let (_, refreshed) = await provider.refreshTrip(context: refresh)
        guard case .success(_, _, _, _, let updated, _) = refreshed else { return XCTFail("Refresh: \(refreshed)") }
        XCTAssertEqual(updated.first?.id, first.id)
        let next = try XCTUnwrap(context)
        for later in [true,false] {
            let (_, page) = await provider.queryMoreTrips(context: next, later: later)
            guard case .success(_, _, _, _, let more, _) = page else { return XCTFail("Paging: \(page)") }
            XCTAssertFalse(more.isEmpty)
            print("IMTAKT page",later,more.count)
        }
    }

    func testRailAndArrivalTimeWithStationIDs() async throws {
        let morning = try nextMorning()
        let (_, found) = await provider.suggestLocations(constraint: "München Hbf")
        guard case .success(let suggestions) = found else { return XCTFail("Search: \(found)") }
        let id = try XCTUnwrap(suggestions.first?.location.id)
        let (_, result) = await provider.queryDepartures(stationId: id, time: morning, maxDepartures: 25)
        guard case .success(let boards) = result else { return XCTFail("Rail: \(result)") }
        let rows = boards.flatMap(\.departures)
        let train = try XCTUnwrap(rows.first { $0.line.product == .regionalTrain })
        let (_, detail) = await provider.queryJourneyDetail(context: try XCTUnwrap(train.journeyContext))
        guard case .success(_, let leg) = detail else { return XCTFail("Rail run: \(detail)") }
        XCTAssertGreaterThan(leg.path.count, 1)
        print("IMTAKT rail", train.line.label ?? "", leg.intermediateStops.count, "intermediate stops", leg.path.count, "points")

        let (_, nearby) = await provider.queryNearbyLocations(location: Location(lat: 48075370, lon: 11666973))
        guard case .success(let stops) = nearby else { return XCTFail("Nearby: \(nearby)") }
        let initial = try XCTUnwrap(stops.first?.id)
        let (_, plan) = await provider.queryTrips(from: Location(id: initial), via: nil, to: Location(id: id),
                                                   date: morning, departure: false)
        guard case .success(_, _, _, _, let results, _) = plan else { return XCTFail("Arrive: \(plan)") }
        XCTAssertTrue(results.contains { $0.plannedArrivalTime <= morning })
    }

    private func nextMorning() throws -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        return try XCTUnwrap(calendar.nextDate(after: Date(), matching: DateComponents(hour: 8), matchingPolicy: .nextTime))
    }
}
