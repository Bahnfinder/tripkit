import XCTest
@testable import TripKit

/// Live integration checks against ImTakt. The historic DB fixtures use an unrelated schema.
@available(macOS 12, *)
final class DbProviderTests: XCTestCase {
    let provider = DbProvider()

    func testSearchBoardAndRun() async throws {
        let (_, found) = await provider.suggestLocations(constraint: "Neubiberg", types: [.station])
        guard case .success(let suggestions) = found else { return XCTFail("Search: \(found)") }
        let kaiser = try XCTUnwrap(suggestions.first { $0.location.name?.contains("Kaiserstraße") == true }?.location)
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
            guard case .success(let boards) = result else { return XCTFail("Board: \(result)") }
            let rows = try XCTUnwrap(boards.first?.departures)
            XCTAssertTrue(rows.allSatisfy { $0.journeyContext != nil })
            print("IMTAKT departures",rows.count)
            guard key == id else { continue }
            let context = try XCTUnwrap(rows.first?.journeyContext)
            let (_, detail) = await provider.queryJourneyDetail(context: context)
            guard case .success(_, let leg) = detail else { return XCTFail("Detail: \(detail)") }
            XCTAssertTrue(([leg.departure,leg.arrival] + leg.intermediateStops.map(\.location)).contains { $0.id == id })
            XCTAssertGreaterThan(leg.path.count, 1)
            print("IMTAKT run",leg.line.label ?? "",leg.intermediateStops.count,"intermediate stops",leg.path.count,"points")
        }
        let (_, arrival) = await provider.queryDepartures(stationId: id, departures: false, time: morning, maxDepartures: 5)
        guard case .success(let arrivals) = arrival else { return XCTFail("Arrivals: \(arrival)") }
        XCTAssertFalse(arrivals.flatMap(\.departures).isEmpty)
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
