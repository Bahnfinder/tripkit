import CoreLocation
import Foundation
import SwiftyJSON

/// Keeps Bahnfinder's .DB identity. All network requests use ImTakt.
/// https://imtakt.dev/http-api • https://api.imtakt.dev/v1/openapi.json
public class DbProvider: AbstractNetworkProvider {
    static let API_BASE = "https://api.imtakt.dev/v1/"
    public override var supportedLanguages: Set<String> { ["de"] }
    public override var supportedQueryTraits: Set<QueryTrait> { [.maxChanges, .minChangeTime] }

    public init() {
        super.init(networkId: .DB)
    }

    private func request(_ path: String, _ body: [String: Any]? = nil) -> HttpRequest {
        let request = HttpRequest(urlBuilder: UrlBuilder(path: Self.API_BASE + path, encoding: .utf8))
        // Saved station searches can reveal the complete location history.
        request.containsPrivateLocation = true
        if var body = body {
            body["view"] = "full"
            request.setPostPayload(JSON(body).rawString(options: []))
            request.setContentType("application/json")
        }
        return request
    }

    private func load<R>(_ request: HttpRequest, completion: @escaping (HttpRequest, R) -> Void,
                         failure: @escaping (Error) -> R, parse: @escaping (JSON) throws -> R) -> AsyncRequest {
        makeRequest(request) {
            let json = try self.getResponse(from: request)
            let result = try parse(json)
            completion(request, result)
        } errorHandler: { error in
            completion(request, failure(error))
        }
    }

    private static let seconds = ISO8601DateFormatter()
    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter
    }()

    private func date(_ value: JSON) -> Date? {
        guard let string = value.string else { return nil }
        return Self.fractional.date(from: string) ?? Self.seconds.date(from: string)
    }

    // MARK: Stations and saved locations

    /// A Vendo location ID has a name and often coordinates. Its numeric EVA
    /// must never be treated as a GTFS ID or submitted as a fuzzy station name.
    private let resolvedStations = NSCache<NSString, Location>()

    struct LegacyStation {
        let name: String
        let position: CLLocation?

        private static func fields(_ id: String) -> [String: String] {
            var fields: [String: String] = [:]
            for part in id.split(separator: "@") {
                let pair = part.split(separator: "=", maxSplits: 1)
                if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
            }
            return fields
        }

        init?(_ id: String) {
            let id = id.hasPrefix("A=1A=1@") ? String(id.dropFirst(3)) : id
            guard id.hasPrefix("A=1@") else { return nil }
            let fields = Self.fields(id)
            guard fields["A"] == "1", let name = fields["O"], !name.isEmpty else { return nil }
            self.name = name
            position = Self.position(fields)
        }

        static func position(in id: String) -> CLLocation? {
            position(fields(id))
        }

        private static func position(_ fields: [String: String]) -> CLLocation? {
            if let x = Double(fields["X"] ?? ""), let y = Double(fields["Y"] ?? ""),
               abs(x) <= 180e6, abs(y) <= 90e6, x != 0 || y != 0 {
                return CLLocation(latitude: y / 1e6, longitude: x / 1e6)
            }
            return nil
        }

        static func tokens(_ input: String) -> [String] {
            let text = input.lowercased()
                .replacingOccurrences(of: "(?:omni)?busbahnhof", with: " zob ", options: .regularExpression)
                .replacingOccurrences(of: "hauptbahnhof", with: "hbf")
                .replacingOccurrences(of: "straße", with: "str").replacingOccurrences(of: "strasse", with: "str")
                .replacingOccurrences(of: "bahnhof", with: "bhf")
                .replacingOccurrences(of: "abzweigung", with: "abzw")
                .replacingOccurrences(of: #"\b([ablk])(?=\d)"#, with: "$1 ", options: .regularExpression)
            return text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map {
                switch $0 {
                case "bf": return "bhf"
                case "busbf", "busbhf": return "zob"
                default: return String($0)
                }
            }
        }

        private func words(_ input: String) -> Set<String> { Set(Self.tokens(input)) }

        // MARK: Same stop, several ImTakt stations

        struct Group {
            let representative: Location
            let members: [Location]
        }

        /// ImTakt lists each side of a street (and some foreign feed copies) as a station of
        /// its own. A Vendo station covered all of them, so treat same-named neighbours as one stop.
        static func group(_ candidates: [Location], radius: Double = 150) -> [Group] {
            var groups: [(key: Set<String>, anchor: Location, members: [Location])] = []
            for item in candidates {
                let key = Set(tokens(item.getUniqueLongName()))
                if let index = groups.firstIndex(where: { $0.key == key && distance($0.anchor, item) <= radius }) {
                    groups[index].members.append(item)
                } else {
                    groups.append((key, item, [item]))
                }
            }
            return groups.map { Group(representative: preferred($0.members), members: $0.members) }
        }

        private static func distance(_ a: Location, _ b: Location) -> Double {
            guard let point = b.coord, a.coord != nil else { return .infinity }
            return a.getDistance(from: CLLocation(latitude: Double(point.lat) / 1e6, longitude: Double(point.lon) / 1e6))
        }

        /// Deterministic, independent of the search position: German feed, most modes, lowest ID.
        static func preferred(_ members: [Location]) -> Location {
            members.min { a, b in
                let germanA = a.id?.hasPrefix("de_") == true, germanB = b.id?.hasPrefix("de_") == true
                if germanA != germanB { return germanA }
                let modesA = a.products?.count ?? 0, modesB = b.products?.count ?? 0
                if modesA != modesB { return modesA > modesB }
                return (a.id ?? "") < (b.id ?? "")
            }!
        }

        // MARK: Names

        /// Vendo platform areas such as "München Hbf Gl.27-36" belong to the station itself.
        private var title: String {
            name.replacingOccurrences(of: #"(?i)\s+Gl\.?\s*\d+[a-z]?(?:\s*-\s*\d+[a-z]?)?(?=\s*(?:,|$))"#,
                                      with: "", options: .regularExpression)
        }

        /// Vendo meta stations ("HAMBURG") stand for the whole city. Use its main station.
        var hub: String? {
            guard !name.contains(","), name.count >= 3, name == name.uppercased(), name != name.lowercased(),
                  name.allSatisfy({ $0.isLetter || $0 == "-" || $0 == " " }) else { return nil }
            return name.lowercased().capitalized + " Hbf"
        }

        // Accept initialled street names only with a substantial unchanged name component
        // and a second independent anchor (locality or a matching street suffix).
        private func abbreviated(_ original: String, _ value: String, matchingPlace: Bool = false) -> Bool {
            let source = Self.tokens(original), result = Self.tokens(value)
            guard value.contains("."), source.count == result.count, source.count >= 3 else { return false }
            var identical = 0, distinctive = false
            for (a, b) in zip(source, result) {
                if a == b {
                    identical += 1
                    if a.count >= 5 { distinctive = true }
                } else if !a.hasPrefix(b) || !value.lowercased().contains(b + ".") {
                    return false
                }
            }
            return distinctive && (identical >= 2 || (matchingPlace && identical >= 1))
        }

        // Restrict administrative abbreviations to the locality. Never discard arbitrary
        // parentheses in stop names (e.g. Nord/Süd, a street or a different municipality).
        private var parts: (stop: String, city: String) {
            let fields = title.components(separatedBy: ",")
            let stop = fields[0].trimmingCharacters(in: .whitespaces)
            let city = fields.dropFirst().joined(separator: ",").trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"(?i)\s+(?:\(Kreis\b.*|\(Bayern\)|a\.\s*Lech|am Bodensee|bei .+)$"#,
                                      with: "", options: .regularExpression)
            return (stop, city)
        }

        var searchName: String {
            if let hub = hub { return hub }
            let (stop, city) = parts
            let simple = stop.replacingOccurrences(of: #"(?i)\s*\((?:S|U|S\+U|U\+S|tief)\)$"#,
                                                   with: "", options: .regularExpression)
            return [city, simple].filter { !$0.isEmpty }.joined(separator: ", ")
        }

        private static func captures(_ text: String, _ pattern: String) -> [[String]] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
                (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
            }
        }

        /// One substitution, insertion, deletion or transposition.
        private static func nearlyEqual(_ a: String, _ b: String) -> Bool {
            let x = Array(a), y = Array(b)
            if x.count == y.count {
                let diff = x.indices.filter { x[$0] != y[$0] }
                return diff.count <= 1 || (diff.count == 2 && diff[1] == diff[0] + 1 &&
                                           x[diff[0]] == y[diff[1]] && x[diff[1]] == y[diff[0]])
            }
            guard abs(x.count - y.count) == 1 else { return false }
            let (long, short) = x.count > y.count ? (x, y) : (y, x)
            var i = 0
            while i < short.count, long[i] == short[i] { i += 1 }
            return Array(long[(i + 1)...]) == Array(short[i...])
        }

        /// The stop next to the saved position whose words all recur in the other name,
        /// allowing initials ("A.-Bebel-Str."), cut localities ("Meckl"), joined abbreviations
        /// ("Skand.kai"), compound spellings ("Helbach-Haus") and a single typo in long words.
        /// Returns the number of unmatched candidate words for tie-breaking.
        func containment(_ location: Location) -> Int? {
            let (stop, city) = parts
            let original = (stop + " " + city).lowercased()
            let dotted = Set(Self.captures(original, #"(\p{L}+)\."#).map { Self.tokens($0[0]).joined() })
            let joined = Self.captures(original, #"(\p{L}{2,})\.(\p{L}{2,})"#).map { ($0[0], $0[1]) }
            let pieces = Set(joined.flatMap { [$0.0, $0.1] })
            // A name made only of the town and generic words ("Bahnhof, Teststadt") must not turn into
            // any stop of that town, and a qualifier ("Hafen (Nord)", "Süd") must recur in the candidate.
            let distinctive = words(stop).subtracting(words(city)).subtracting(["bhf", "hbf", "str", "s", "u"])
            let qualifiers = Self.tokens(Self.captures(stop, #"\(([^()]*)\)"#).map { $0[0] }.joined(separator: " "))
            // Vendo marks some towns with their region, e.g. "Petershausen(Obb)" or "Schönberg (Meckl)".
            let regions: Set<String> = ["obb", "oberbay", "bay", "bayern", "ndb", "opf", "ofr", "mfr", "ufr", "schwab",
                                        "württ", "westf", "rheinl", "sachs", "thür", "meckl", "holst", "hess",
                                        "pfalz", "baden", "brandenb", "oldb", "kr", "kreis"]
            let required = Set(qualifiers).subtracting(regions).union(Set(Self.tokens(stop)).intersection(["nord", "süd", "ost", "west", "oben", "unten", "tief"]))
            func variants(_ text: String) -> [[String]] {
                [Self.tokens(text), Self.tokens(text.replacingOccurrences(of: "-", with: ""))]
            }
            func same(_ a: String, _ b: String) -> Bool {
                a == b || (b.hasPrefix(a) && (dotted.contains(a) || a.count >= 4)) ||
                    (a.count >= 7 && b.count >= 7 && Self.nearlyEqual(a, b))
            }
            func pair(_ p: (String, String), _ b: String) -> Bool {
                b.count > p.0.count + p.1.count && b.hasPrefix(p.0) && b.hasSuffix(p.1)
            }
            var best: Int?
            for sourceWords in variants(original) {
                let source = Set(sourceWords).subtracting(pieces)
                guard !source.isEmpty || !joined.isEmpty else { continue }
                for candidateWords in variants(location.getUniqueLongName()) {
                    let candidate = Set(candidateWords)
                    guard !candidate.isEmpty else { continue }
                    let covered = candidate.filter { b in source.contains { same($0, b) } || joined.contains { pair($0, b) } }
                    if source.allSatisfy({ a in candidate.contains { same(a, $0) } }),
                       joined.allSatisfy({ p in candidate.contains { pair(p, $0) } }) {
                        best = min(best ?? .max, candidate.count - covered.count)
                    }
                    if covered.count == candidate.count,
                       candidate.contains(where: { b in distinctive.contains { same($0, b) } }),
                       required.allSatisfy({ a in candidate.contains { same(a, $0) } }) {
                        best = 0
                    }
                }
            }
            return best
        }

        // MARK: Ranking

        private func score(_ location: Location) -> Int? {
            guard let title = location.name else { return nil }
            let full = words(self.title)
            let candidate = words(location.getUniqueLongName())
            guard !full.isEmpty, !candidate.isEmpty else { return nil }
            guard let position = position else { return full == candidate ? 0 : nil }
            guard location.coord != nil else { return nil }
            let distance = location.getDistance(from: position)
            let modes = location.products ?? []
            let rail = modes.contains(.suburbanTrain) || modes.contains(.regionalTrain) || modes.contains(.highSpeedTrain)
            let metro = modes.contains(.subway)
            if let hub = hub {
                return rail && words(hub) == candidate && distance <= 15_000 ? 11 : nil
            }
            guard distance <= 600 else { return nil }
            let (stop, city) = parts
            let local = words(stop)
            let place = words(city)
            let qualified = local.union(place)
            let marker = stop.uppercased()
            let subwayOnly = marker.hasSuffix("(U)")
            let trainOnly = marker.hasSuffix("(S)") || marker.hasSuffix("(TIEF)")
            let interchange = marker.hasSuffix("(S+U)") || marker.hasSuffix("(U+S)")
            if subwayOnly || trainOnly {
                // A bus stop called "U Markt" is not necessarily the underground station.
                guard subwayOnly ? metro : rail else { return nil }
            }
            if full == candidate { return 0 }
            if distance <= 200, qualified == candidate { return 1 }
            if distance <= 120, !local.isEmpty, local == candidate, location.place == nil { return 2 }
            if distance <= 160, local.count >= 2, local == candidate, location.place != nil { return 2 }
            if full.isSubset(of: candidate), full.count >= 2, distance <= 200 { return 3 }

            let modal = Set(["u", "s"])
            var exact = qualified == candidate || (!local.isEmpty && local == candidate)
            if subwayOnly || trainOnly || interchange {
                let base = local.subtracting(modal.union(["tief"]))
                // "Wandsbeker Chaussee (Hammer Straße) (S+U)", only if no stop carries the full name.
                let plain = words(stop.replacingOccurrences(of: #"\s*\([^()]*\)"#, with: "", options: .regularExpression))
                    .subtracting(modal.union(["tief"]))
                let target = candidate.subtracting(modal)
                if !base.isEmpty, target == base || target == base.union(place) {
                    if distance <= 200 { return 4 }
                    exact = true
                } else if !plain.isEmpty, target == plain || target == plain.union(place) {
                    exact = true
                }
                if distance <= 200, subwayOnly || trainOnly, !base.isEmpty,
                   location.place == nil || words(location.place ?? "") == place,
                   let bracket = title.range(of: #" \([^()]+\)$"#, options: .regularExpression),
                   words(String(title[bracket])).isDisjoint(with: ["nord", "süd", "ost", "west", "oben", "tief"]),
                   words(String(title[..<bracket.lowerBound])).subtracting(modal) == base {
                    return 5
                }
            }

            if distance <= 200 {
                // E.g. "Bahnhof, Neubiberg" vs "Neubiberg", or "Fulda" vs "Fulda Bahnhof".
                // Require rail service and all remaining name components, not just the city.
                if rail, !qualified.isEmpty {
                    let base = qualified.subtracting(["bhf"])
                    let target = candidate.subtracting(["bhf"])
                    if !base.isEmpty, base == target, qualified.contains("bhf") || candidate.contains("bhf") { return 5 }
                    // Place-prefixed railway stops such as "Hamburg-Altona" and "Hamburg Jungfernstieg".
                    if city.isEmpty, let split = stop.firstIndex(where: { $0 == "-" || $0 == " " }),
                       distance <= (stop[split] == "-" ? 160 : 120), stop[..<split].count >= 4 {
                        let suffix = words(String(stop[stop.index(after: split)...]))
                        if suffix.count == 1, let direction = suffix.first, ["ost", "west", "nord", "süd"].contains(direction),
                           candidate == [direction + "bhf"], distance <= 100 { return 6 }
                        let bare = String(title.prefix { $0 != "(" })
                        if !suffix.isEmpty, suffix == words(bare), suffix.isDisjoint(with: ["hbf", "bhf", "ost", "west", "nord", "süd"]),
                           words(title).subtracting(suffix).isDisjoint(with: ["ost", "west", "nord", "süd", "tief"]) {
                            return 6
                        }
                    }
                }
                if distance <= 50, let municipality = location.place {
                    if words(municipality) == place, abbreviated(stop, title, matchingPlace: true) { return 7 }
                    if abbreviated(stop, municipality + " " + title) { return 7 }
                }
                if distance <= 50, local.count >= 2 {
                    let district = title.replacingOccurrences(of: #"(?i)\(Kr\.? [^)]+\)"#, with: "", options: .regularExpression)
                    if district != title, words(district) == local { return 7 }
                }
            }
            // The same name a little further away, e.g. a stop moved along its street.
            if exact { return 8 }
            if distance <= 60, containment(location) != nil { return 9 }
            return nil
        }

        func match(_ candidates: [Location]) -> Location? {
            try? select(candidates, permanent: false)
        }

        func select(_ candidates: [Location], permanent: Bool) throws -> Location? {
            struct Hit { let group: Group; let rank: Int; let extra: Int; let distance: Double }
            let hits = Self.group(candidates).compactMap { group -> Hit? in
                let scored = group.members.compactMap { item -> Hit? in
                    guard let rank = score(item) else { return nil }
                    let distance = position.map { item.getDistance(from: $0) } ?? 0
                    return Hit(group: group, rank: rank, extra: rank == 9 ? containment(item) ?? 0 : 0, distance: distance)
                }
                return scored.min { ($0.rank, $0.extra, $0.distance) < ($1.rank, $1.extra, $1.distance) }
            }
            guard let best = hits.min(by: { ($0.rank, $0.extra) < ($1.rank, $1.extra) }) else { return nil }
            let top = hits.filter { $0.rank == best.rank && $0.extra == best.extra }.sorted { $0.distance < $1.distance }
            if permanent {
                // A fuzzy tie between different stops must survive as a legacy ID, even if a
                // second search would return only one of the alternatives.
                guard let first = top.first, position != nil else { return nil }
                if top.dropFirst().contains(where: { $0.distance - first.distance < 30 }) {
                    throw StationResolutionError.ambiguous
                }
                return first.group.representative
            }
            // A German station may also be listed by neighbouring countries' feeds.
            let german = top.filter { $0.group.representative.id?.hasPrefix("de_") == true }
            let ordered = german.isEmpty ? top : german
            if ordered.count > 1, ordered[1].distance - ordered[0].distance < 30 { return nil }
            return ordered.first?.group.representative
        }

        /// Last resort for renamed stops: one stop right at the saved position and nothing
        /// else nearby, e.g. "Hittfeld IGS" → "Hittfeld, Realschule".
        func nearest(_ candidates: [Location]) -> Location? {
            guard hub == nil, let position = position else { return nil }
            let near = Self.group(candidates).compactMap { group -> (Location, Double)? in
                let distances = group.members.filter { $0.coord != nil }.map { $0.getDistance(from: position) }
                return distances.min().map { (group.representative, $0) }
            }.sorted { $0.1 < $1.1 }
            guard let first = near.first, first.1 <= 100 else { return nil }
            if near.count > 1, near[1].1 < max(5 * first.1, 100) { return nil }
            return first.0
        }
    }

    public enum StationResolutionError: Error {
        case invalidInput, ambiguous, notFound
    }

    /// Suffixes (including EVA and version) change across DB responses.
    /// Keep the name as well as both signed coordinates for disambiguation.
    public static func legacyStationKey(_ id: String) -> String? {
        guard let station = LegacyStation(id), let point = station.position else { return nil }
        let x = Int((point.coordinate.longitude * 1e6).rounded())
        let y = Int((point.coordinate.latitude * 1e6).rounded())
        return "A=1@O=\(station.name)@X=\(x)@Y=\(y)"
    }

    /// Resolve for persistence without aliasing the result to the historical ID.
    @discardableResult
    public func resolveLegacyStation(_ id: String, completion: @escaping (Result<Location, Error>) -> Void) -> AsyncRequest {
        guard let key = Self.legacyStationKey(id), let legacy = LegacyStation(key) else {
            completion(.failure(StationResolutionError.invalidInput))
            return AsyncRequest(task: nil)
        }
        let chain = RunRequest(task: nil)
        resolve(key, legacy: legacy, chain: chain, permanent: true) { _, result in
            completion(result.flatMap { location in
                guard let location = location else { return .failure(StationResolutionError.notFound) }
                return .success(location)
            })
        }
        return chain
    }

    /// Resolve saved Vendo LIDs before issuing any board or routing request.
    /// Only the resolved ImTakt ID travels to the planner. Keep the saved ID in the app.
    private func resolve(_ id: String, legacy: LegacyStation, chain: RunRequest, permanent: Bool = false,
                         completion: @escaping (HttpRequest, Result<Location?, Error>) -> Void) {
        let key = (Self.legacyStationKey(id) ?? id) as NSString
        if !permanent, let hit = resolvedStations.object(forKey: key) {
            completion(request("find"), .success(hit))
            return
        }
        // 1. stops around the saved position, 2. a name search, 3. a renamed stop at the position.
        func lookup(_ position: CLLocation?, nearby: [Location]) {
            var body: [String: Any] = ["limit": 16, "granularity": "station"]
            if let position = position {
                body["lat"] = position.coordinate.latitude
                body["lng"] = position.coordinate.longitude
            } else {
                body["query"] = legacy.hub ?? (permanent ? legacy.searchName : legacy.name.components(separatedBy: ",").reversed()
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", "))
            }
            let req = request("find", body)
            chain.track(makeRequest(req) {
                let candidates = try self.stations(self.getResponse(from: req))
                if let match = try legacy.select(candidates, permanent: permanent) ?? (position == nil ? legacy.nearest(nearby) : nil) {
                    self.resolvedStations.setObject(match, forKey: key)
                    completion(req, .success(match))
                } else if position != nil {
                    lookup(nil, nearby: candidates)
                } else {
                    completion(req, .success(nil))
                }
            } errorHandler: { completion(req, .failure($0)) })
        }
        lookup(legacy.hub == nil ? legacy.position : nil, nearby: [])
    }

    private func splitStation(_ title: String) -> (name: String, place: String?) {
        let parts = title.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return (title, nil) }
        return (parts[1], parts[0])
    }

    private func validID(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix("A=") && !id.hasPrefix("Master:") &&
            !id.hasPrefix("addressAddress") && !id.allSatisfy(\.isNumber) &&
            !id.contains(where: { $0.isWhitespace || $0 == "@" || $0 == "/" }) &&
            id.range(of: #"^-?\d+:-?\d+$"#, options: .regularExpression) == nil
    }

    private func point(lat: Double?, lon: Double?) -> LocationPoint? {
        guard let lat = lat, let lon = lon, abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return LocationPoint(lat: Int((lat * 1e6).rounded()), lon: Int((lon * 1e6).rounded()))
    }

    private func alias(_ station: Location, id: String) -> Location {
        Location(type: .station, id: id, coord: station.coord, place: station.place,
                 name: station.name, products: station.products) ?? station
    }

    private func station(_ json: JSON) -> Location? {
        guard let id = json["stationId"].string ?? json["parentStopId"].string ?? json["id"].string,
              validID(id), let name = json["name"].string, !name.isEmpty else { return nil }
        let coord = point(lat: json["location","lat"].double, lon: json["location","lng"].double)
        let products = json["modes"].arrayValue.flatMap { mode -> [Product] in
            switch mode.stringValue {
            case "rail": return [.regionalTrain, .suburbanTrain, .highSpeedTrain]
            case "bus": return [.bus]
            case "metro": return [.subway]
            case "tram": return [.tram]
            case "ferry": return [.ferry]
            default: return []
            }
        }
        let fields = splitStation(name)
        return Location(type: .station, id: id, coord: coord, place: fields.place, name: fields.name,
                        products: products.isEmpty ? nil : products)
    }

    func stations(_ json: JSON) throws -> [Location] {
        guard let rows = json["matches"].array else { throw ParseError(reason: "ImTakt: missing matches") }
        var seen = Set<String>()
        return rows.compactMap(station).filter { seen.insert($0.id ?? "").inserted }
    }

    /// One entry per stop, not one per street side. Its board includes the other sides.
    private func collapse(_ stations: [Location]) -> [Location] {
        LegacyStation.group(stations).map(\.representative)
    }

    private func acceptsStations(_ types: [LocationType]?) -> Bool {
        guard let types = types, !types.isEmpty else { return true }
        return types.contains(.station) || types.contains(.any)
    }

    public override func suggestLocations(constraint: String, types: [LocationType]?, maxLocations: Int,
                                          completion: @escaping (HttpRequest, SuggestLocationsResult) -> Void) -> AsyncRequest {
        let query = constraint.trimmingCharacters(in: .whitespacesAndNewlines)
        // The background service also searches by saved ID. Avoid replacing
        // the favourite with an ID that older Bahnfinder builds cannot open.
        if acceptsStations(types), let legacy = LegacyStation(query) {
            let chain = RunRequest(task: nil)
            resolve(query, legacy: legacy, chain: chain) { req, result in
                switch result {
                case .success(let match):
                    let locations = match.map { [SuggestedLocation(location: self.alias($0, id: query), priority: 1)] } ?? []
                    completion(req, .success(locations: locations))
                case .failure(let error): completion(req, .failure(error))
                }
            }
            return chain
        }
        guard !query.isEmpty, acceptsStations(types), !query.hasPrefix("A="),
              !(query.count >= 5 && query.allSatisfy(\.isNumber)) else {
            completion(request("find"), .success(locations: []))
            return AsyncRequest(task: nil)
        }
        let limit = maxLocations > 0 ? min(maxLocations, 16) : 16
        let key = query.contains("_") && validID(query) ? "stopId" : "query"
        let req = request("find", [key: query, "limit": limit, "granularity": "station"])
        return load(req, completion: completion, failure: SuggestLocationsResult.failure) { json in
            let locations = self.collapse(try self.stations(json)).prefix(limit)
            return .success(locations: locations.enumerated().map {
                SuggestedLocation(location: $0.element, priority: limit - $0.offset)
            })
        }
    }

    public override func queryNearbyLocations(location: Location, types: [LocationType]?, maxDistance: Int, maxLocations: Int,
                                              completion: @escaping (HttpRequest, NearbyLocationsResult) -> Void) -> AsyncRequest {
        guard acceptsStations(types) else {
            completion(request("find"), .success(locations: []))
            return AsyncRequest(task: nil)
        }
        guard let coord = location.coord else {
            completion(request("find"), .invalidId)
            return AsyncRequest(task: nil)
        }
        let center = CLLocation(latitude: Double(coord.lat) / 1e6, longitude: Double(coord.lon) / 1e6)
        let limit = maxLocations > 0 ? min(maxLocations, 16) : 16
        let req = request("find", ["lat": center.coordinate.latitude, "lng": center.coordinate.longitude,
                                   "granularity": "station", "limit": limit])
        return load(req, completion: completion, failure: NearbyLocationsResult.failure) { json in
            let matches = self.collapse(try self.stations(json)).filter {
                $0.coord != nil && (maxDistance <= 0 || $0.getDistance(from: center) <= Double(maxDistance))
            }.sorted { $0.getDistance(from: center) < $1.getDistance(from: center) }
            return .success(locations: Array(matches.prefix(limit)))
        }
    }

    // MARK: Shared vehicle and event mapping

    private func line(_ json: JSON) -> Line {
        let name = json["line","name"].string ?? json["line"].string ?? "?"
        let label = name.replacingOccurrences(of: " ", with: "")
        let company = json["line","operator"].string ?? json["intel","extended","operatorName"].string
        let product: Product?
        switch json["line","mode"].stringValue {
        case "bus": product = .bus
        case "tram": product = .tram
        case "metro": product = .subway
        case "ferry": product = .ferry
        case "rail":
            if label.range(of: "^S[0-9]", options: .regularExpression) != nil {
                product = .suburbanTrain
            } else if ["ICE","IC","EC","TGV","RJ","NJ","FLX","EX","ECE"].contains(where: label.hasPrefix)
                        || company?.contains("Fernverkehr") == true {
                product = .highSpeedTrain
            } else if label.first?.isNumber == true {
                product = nil // a line number alone does not identify a train category
            } else {
                product = .regionalTrain
            }
        default: product = nil
        }
        return Line(id: json["runId"].string, network: company, product: product, label: label, name: name,
                    style: lineStyle(network: nil, product: product, label: label), attr: nil, message: nil)
    }

    private func message(_ json: JSON) -> String? {
        var notes = json["alerts"].arrayValue.compactMap { $0["description"].string ?? $0["header"].string }
        for text in json["messages"].arrayValue.compactMap(\.string) where !notes.contains(text) {
            notes.append(text)
        }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }

    private func cancelled(_ json: JSON) -> Bool {
        json["cancelled"].boolValue || json["tripCancelled"].boolValue || json["skipped"].boolValue
    }

    private func journey(_ json: JSON) -> DbJourneyContext? {
        guard let id = json["runId"].string, id.hasPrefix("imtakt_run_") else { return nil }
        return DbJourneyContext(journeyId: id)
    }

    // MARK: Station boards

    public override func queryDepartures(stationId: String, departures: Bool, time: Date?, maxDepartures: Int, equivs: Bool,
                                         completion: @escaping (HttpRequest, QueryDeparturesResult) -> Void) -> AsyncRequest {
        let limit = maxDepartures > 0 ? min(maxDepartures, 80) : 40
        var body: [String: Any] = ["direction": departures ? "depart" : "arrive", "limit": limit, "windowMinutes": 720]
        if let time = time { body["at"] = Self.seconds.string(from: time) }
        func status(_ id: String) -> HttpRequest {
            var query = body
            query["stopId"] = id
            return request("status", query)
        }
        func fetch(_ resolved: String) -> AsyncRequest {
            let chain = RunRequest(task: nil)
            let main = status(resolved)
            func finish(_ json: JSON, _ sides: [JSON]) {
                do {
                    completion(main, try self.board(json, id: stationId, limit: limit, resolvedID: resolved, siblings: sides))
                } catch {
                    completion(main, .failure(error))
                }
            }
            chain.track(makeRequest(main) {
                let json = try self.getResponse(from: main)
                guard let stop = self.station(json["station"]), stop.id == resolved else { return finish(json, []) }
                self.siblings(of: stop, chain: chain) { ids in
                    self.collect(ids.map(status), chain: chain) { finish(json, $0) }
                }
            } errorHandler: { completion(main, .failure($0)) })
            return chain
        }
        if let legacy = LegacyStation(stationId) {
            let chain = RunRequest(task: nil)
            resolve(stationId, legacy: legacy, chain: chain) { req, result in
                switch result {
                case .success(let match):
                    guard let resolved = match?.id else { return completion(req, .invalidStation) }
                    chain.track(fetch(resolved))
                case .failure(let error): completion(req, .failure(error))
                }
            }
            return chain
        }
        guard validID(stationId) else {
            completion(request("status"), .invalidStation)
            return AsyncRequest(task: nil)
        }
        return fetch(stationId)
    }

    private let siblingStations = NSCache<NSString, NSArray>()

    /// Same-named ImTakt stations around a stop, e.g. the other side of the street.
    private func siblings(of stop: Location, chain: RunRequest, completion: @escaping ([String]) -> Void) {
        guard let id = stop.id, let coord = stop.coord else { return completion([]) }
        if let cached = siblingStations.object(forKey: id as NSString) as? [String] { return completion(cached) }
        let req = request("find", ["lat": Double(coord.lat) / 1e6, "lng": Double(coord.lon) / 1e6,
                                   "granularity": "station", "limit": 16])
        chain.track(makeRequest(req) {
            let nearby = try self.stations(self.getResponse(from: req)).filter { $0.id != id }
            let ids = (LegacyStation.group([stop] + nearby).first?.members ?? []).compactMap(\.id).filter { $0 != id }
            self.siblingStations.setObject(ids as NSArray, forKey: id as NSString)
            completion(ids)
        } errorHandler: { _ in completion([]) })
    }

    /// Load the boards of all street sides. A missing side must not hide the others.
    private func collect(_ requests: [HttpRequest], chain: RunRequest, completion: @escaping ([JSON]) -> Void) {
        guard !requests.isEmpty else { return completion([]) }
        let lock = NSLock()
        var results = [JSON?](repeating: nil, count: requests.count), open = requests.count
        for (index, req) in requests.enumerated() {
            func done(_ json: JSON?) {
                lock.lock()
                results[index] = json
                open -= 1
                let finished = open == 0
                lock.unlock()
                if finished { completion(results.compactMap { $0 }) }
            }
            chain.track(makeRequest(req) { done(try self.getResponse(from: req)) } errorHandler: { _ in done(nil) })
        }
    }

    func board(_ json: JSON, id: String, limit: Int, resolvedID: String? = nil, siblings: [JSON] = []) throws -> QueryDeparturesResult {
        guard let stop = station(json["station"]), let rows = json["departures"].array else {
            throw ParseError(reason: "ImTakt: missing station board")
        }
        if let resolvedID = resolvedID {
            guard stop.id == resolvedID else { return .invalidStation }
        } else if let legacy = LegacyStation(id) {
            guard legacy.match([stop]) != nil else { return .invalidStation }
        } else if stop.id != id {
            return .invalidStation
        }
        // Both directions use the same departures array. Bahnfinder requires a
        // journey context when a row is tapped, including for bus and tram.
        func entries(_ rows: [JSON], at side: Location) -> [Departure] {
            rows.compactMap { row -> Departure? in
                guard let planned = date(row["plannedTime"]), let context = journey(row) else { return nil }
                if side.id != id {
                    context.savedStationID = id
                    context.imTaktStationID = side.id
                }
                let predicted = row["realTime"].boolValue ? date(row["predictedTime"]) : nil
                return Departure(plannedTime: planned, predictedTime: predicted, line: line(row),
                                 position: row["platform"].string, plannedPosition: row["scheduledPlatform"].string,
                                 cancelled: cancelled(row), destination: Location(anyName: row["direction"].string),
                                 capacity: nil, message: message(row), journeyContext: context)
            }
        }
        var items = entries(rows, at: stop)
        if !rows.isEmpty && items.isEmpty { throw ParseError(reason: "ImTakt: no usable board entries") }
        // A full side ends earlier than the others. Do not show a later window with that side missing.
        var horizon = rows.count >= limit ? items.last?.plannedTime : nil
        var seen = Set(items.map { "\(($0.journeyContext as? DbJourneyContext)?.journeyId ?? "")@\($0.plannedTime.timeIntervalSince1970)" })
        for other in siblings {
            guard let side = station(other["station"]), side.id != stop.id, let sideRows = other["departures"].array else { continue }
            let extra = entries(sideRows, at: side).filter {
                seen.insert("\(($0.journeyContext as? DbJourneyContext)?.journeyId ?? "")@\($0.plannedTime.timeIntervalSince1970)").inserted
            }
            if sideRows.count >= limit, let last = extra.last?.plannedTime { horizon = min(horizon ?? last, last) }
            items += extra
        }
        if !siblings.isEmpty {
            items = items.enumerated().sorted { ($0.element.plannedTime, $0.offset) < ($1.element.plannedTime, $1.offset) }.map(\.element)
            if let horizon = horizon { items = items.filter { $0.plannedTime <= horizon } }
        }
        return .success(departures: [StationDepartures(stopLocation: alias(stop, id: id),
                                                       departures: Array(items.prefix(limit)), lines: [])])
    }

    // MARK: Stops, trips and walks

    private func event(_ json: JSON, at location: Location, departure: Bool, leg: Bool = false,
                       entireRunCancelled: Bool = false) -> StopEvent? {
        let planned = date(json[departure ? "plannedDeparture" : "plannedArrival"])
        let actual = date(json[departure ? "departure" : "arrival"])
        guard let time = planned ?? actual else { return nil }
        let platform = leg && !departure ? "arrivalPlatform" : "platform"
        let scheduled = leg && !departure ? "scheduledArrivalPlatform" : "scheduledPlatform"
        return StopEvent(location: location, plannedTime: time,
                         predictedTime: json["realTime"].boolValue ? actual : nil,
                         plannedPlatform: json[scheduled].string, predictedPlatform: json[platform].string,
                         cancelled: entireRunCancelled || cancelled(json))
    }

    private func stops(_ json: JSON, selection: DbJourneyContext? = nil) throws -> [Stop] {
        try json["stops"].arrayValue.map { row in
            guard var location = station(row["stop"]) else { throw ParseError(reason: "ImTakt: invalid stop") }
            if let original = selection?.savedStationID, location.id == selection?.imTaktStationID {
                location = alias(location, id: original)
            }
            let all = cancelled(json)
            return Stop(location: location,
                        departure: event(row, at: location, departure: true, entireRunCancelled: all),
                        arrival: event(row, at: location, departure: false, entireRunCancelled: all),
                        message: message(row))
        }
    }

    private func vehicle(_ json: JSON, start: StopEvent, end: StopEvent, intermediate: [Stop],
                         path: [LocationPoint] = [], selection: DbJourneyContext? = nil) throws -> PublicLeg {
        guard let context = selection ?? journey(json) else { throw ParseError(reason: "ImTakt: missing run ID") }
        let destination = json["direction"].string.map { Location(anyName: $0) } ?? end.location
        let route = ([start.location] + intermediate.map(\.location) + [end.location]).compactMap(\.coord)
        let coaches = json["line","mode"].string == "rail" ?
            DbWagonSequenceContext(time: start.plannedTime, lineType: "imtakt", lineNumber: context.journeyId,
                                   locationId: start.location.id ?? "") : nil
        return PublicLeg(line: line(json), destination: destination, departure: start, arrival: end,
                         intermediateStops: intermediate, message: message(json), path: path.count > 1 ? path : route,
                         journeyContext: context, wagonSequenceContext: coaches, loadFactor: nil)
    }

    private func leg(_ row: JSON) throws -> Leg {
        guard let origin = station(row["origin"]), let destination = station(row["destination"]),
              let start = event(row, at: origin, departure: true, leg: true),
              let end = event(row, at: destination, departure: false, leg: true) else {
            throw ParseError(reason: "ImTakt: incomplete leg")
        }
        if row["line","mode"].string == "walk" {
            return IndividualLeg(type: .walk, departureTime: date(row["departure"]) ?? start.time, departure: origin,
                                 arrival: destination, arrivalTime: date(row["arrival"]) ?? end.time,
                                 distance: 0, path: [origin.coord, destination.coord].compactMap { $0 })
        }
        let segment = try stops(row)
        return try vehicle(row, start: start, end: end, intermediate: Array(segment.dropFirst().dropLast()))
    }

    private func endpoint(_ location: Location) -> Any? {
        if let id = location.id {
            if location.type == .station, validID(id) { return ["stopId": id] }
            // Legacy address and POI IDs refer to coordinates, not stations.
            if id.hasPrefix("A=2@") || id.hasPrefix("A=4@") || id.hasPrefix("A=16@"),
               let position = LegacyStation.position(in: id) {
                return ["lat": position.coordinate.latitude, "lng": position.coordinate.longitude]
            }
        }
        if let point = location.coord {
            return ["lat": Double(point.lat) / 1e6, "lng": Double(point.lon) / 1e6]
        }
        return location.name
    }

    public override func queryTrips(from: Location, via: Location?, to: Location, date: Date, departure: Bool,
                                    tripOptions: TripOptions, completion: @escaping (HttpRequest, QueryTripsResult) -> Void) -> AsyncRequest {
        // Resolve legacy stations once. Paging must reuse the same stops as the initial plan.
        let chain = RunRequest(task: nil)
        var points = [from, via, to]
        let unknown: [QueryTripsResult] = [.unknownFrom, .unknownVia, .unknownTo]
        func next(_ index: Int) {
            guard index < points.count else {
                let context = Context(from: points[0] ?? from, via: points[1], to: points[2] ?? to,
                                      date: date, departure: departure, laterContext: nil,
                                      earlierContext: nil, tripOptions: tripOptions)
                chain.track(plan(context, later: nil, completion: completion))
                return
            }
            guard let id = points[index]?.id, let legacy = LegacyStation(id) else { return next(index + 1) }
            resolve(id, legacy: legacy, chain: chain) { req, result in
                switch result {
                case .success(let match):
                    guard let match = match else { return completion(req, unknown[index]) }
                    points[index] = match
                    next(index + 1)
                case .failure(let error): completion(req, .failure(error))
                }
            }
        }
        next(0)
        return chain
    }

    public override func queryMoreTrips(context: QueryTripsContext, later: Bool,
                                        completion: @escaping (HttpRequest, QueryTripsResult) -> Void) -> AsyncRequest {
        guard let context = context as? Context, later ? context.canQueryLater : context.canQueryEarlier else {
            completion(request("journeys/plan"), .sessionExpired)
            return AsyncRequest(task: nil)
        }
        return plan(context, later: later, completion: completion)
    }

    private func plan(_ context: Context, later: Bool?,
                      completion: @escaping (HttpRequest, QueryTripsResult) -> Void) -> AsyncRequest {
        let path = "journeys/plan" // structured stops, coordinates, via and transfer preferences
        guard let from = endpoint(context.from), let to = endpoint(context.to) else {
            completion(request(path), endpoint(context.from) == nil ? .unknownFrom : .unknownTo)
            return AsyncRequest(task: nil)
        }
        var body: [String: Any] = ["from": from, "to": to, "depth": "extended",
                                   "direction": context.departure ? "depart" : "arrive"]
        body[context.departure ? "when" : "arrive"] = Self.seconds.string(from: context.date)
        if let via = context.via {
            guard let stop = endpoint(via) else {
                completion(request(path), .unknownVia)
                return AsyncRequest(task: nil)
            }
            body["via"] = stop
        }
        if let later = later {
            let cursor = later ? context.laterContext : context.earlierContext
            guard let cursor = cursor, cursor.hasPrefix("imtakt:") else {
                completion(request(path), .sessionExpired)
                return AsyncRequest(task: nil)
            }
            body["pageCursor"] = String(cursor.dropFirst("imtakt:".count))
        }
        var preferences: [String: Any] = ["maxResults": 10]
        let options = context.tripOptions
        if let changes = options.maxChanges {
            preferences["maxTransfers"] = min(10, max(0, changes))
        }
        if let minutes = options.minChangeTime {
            body["minConnectionMinutes"] = min(60, max(0, minutes))
        }
        if let products = options.products, !products.isEmpty, !products.contains(.highSpeedTrain) {
            preferences["excludeLineClasses"] = ["long_distance"]
        }
        body["preferences"] = preferences
        return load(request(path, body), completion: completion, failure: QueryTripsResult.failure) { json in
            try self.trips(json, previous: context, later: later)
        }
    }

    func trips(_ json: JSON, previous: Context?, later: Bool?) throws -> QueryTripsResult {
        guard let rows = json["journeys"].array else { throw ParseError(reason: "ImTakt: missing journeys") }
        var trips: [Trip] = []
        for (index, row) in rows.enumerated() {
            let legs = try row["legs"].arrayValue.map(leg)
            guard let first = legs.first, let last = legs.last else { continue }
            if let products = previous?.tripOptions.products, !products.isEmpty,
               legs.compactMap({ ($0 as? PublicLeg)?.line.product }).contains(where: { !products.contains($0) }) {
                continue
            }
            let id = json["optionIds"][index].string
            let refresh = id.map { DbRefreshTripContext(contextRecon: $0) }
            let price = row["offer","price"]
            var fares = [Fare]()
            if let value = price["amount"].float, let currency = price["currency"].string, value > 0 {
                fares.append(Fare(name: row["offer","label"].string, type: .adult, currency: currency,
                                  fare: value, unitsName: nil, units: nil))
            }
            trips.append(Trip(id: id ?? "", from: first.departure, to: last.arrival, legs: legs,
                              duration: last.arrivalTime.timeIntervalSince(first.departureTime),
                              fares: fares, refreshContext: refresh))
        }
        guard let first = trips.first else { return .noTrips }
        let next = previous.map { old in
            Context(from: old.from, via: old.via, to: old.to, date: old.date, departure: old.departure,
                    laterContext: later == false ? old.laterContext : json["page","later"].string.map { "imtakt:" + $0 },
                    earlierContext: later == true ? old.earlierContext : json["page","earlier"].string.map { "imtakt:" + $0 },
                    tripOptions: old.tripOptions)
        }
        return .success(context: next, from: first.from, via: previous?.via, to: first.to, trips: trips, messages: [])
    }

    public override func refreshTrip(context: RefreshTripContext,
                                     completion: @escaping (HttpRequest, QueryTripsResult) -> Void) -> AsyncRequest {
        guard let saved = context as? DbRefreshTripContext, saved.contextRecon.hasPrefix("opt_") else {
            completion(request("show"), .sessionExpired)
            return AsyncRequest(task: nil)
        }
        return load(request("show", ["optionId": saved.contextRecon]), completion: completion,
                    failure: QueryTripsResult.failure) { json in
            try self.trips(json, previous: nil, later: nil)
        }
    }

    // MARK: Full run and geometry

    private func runPath(_ id: String) -> String? {
        guard id.hasPrefix("imtakt_run_"),
              let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%"))) else { return nil }
        return "trains/" + encoded
    }

    public override func queryJourneyDetail(context: QueryJourneyDetailContext,
                                            completion: @escaping (HttpRequest, QueryJourneyDetailResult) -> Void) -> AsyncRequest {
        guard let saved = context as? DbJourneyContext, let path = runPath(saved.journeyId) else {
            completion(request("trains"), .invalidId)
            return AsyncRequest(task: nil)
        }
        let req = request(path)
        let chain = RunRequest(task: nil)
        let run = makeRequest(req) {
            let data = try self.getResponse(from: req)
            let stops = try self.stops(data, selection: saved)
            guard data["runId"].string == saved.journeyId, stops.count >= 2,
                  let start = stops.first?.departure, let end = stops.last?.arrival else {
                throw ParseError(reason: "ImTakt: incomplete run")
            }
            // A missing shape must not prevent the timetable from opening.
            func finish(_ shape: [LocationPoint]) {
                do {
                    let leg = try self.vehicle(data, start: start, end: end,
                                               intermediate: Array(stops.dropFirst().dropLast()), path: shape, selection: saved)
                    let trip = Trip(id: saved.journeyId, from: leg.departure, to: leg.arrival, legs: [leg],
                                    duration: leg.arrivalTime.timeIntervalSince(leg.departureTime), fares: [])
                    completion(req, .success(trip: trip, leg: leg))
                } catch {
                    completion(req, .failure(error))
                }
            }
            let geometry = self.request(path + "/geometry")
            chain.track(self.makeRequest(geometry) {
                let coordinates = try self.getResponse(from: geometry)["coordinates"].arrayValue
                finish(coordinates.compactMap { self.point(lat: $0[1].double, lon: $0[0].double) })
            } errorHandler: { _ in finish([]) })
        } errorHandler: { completion(req, .failure($0)) }
        chain.track(run)
        return chain
    }

    private final class RunRequest: AsyncRequest {
        private let lock = NSLock()
        private var cancelled = false
        private var children: [AsyncRequest] = []

        func track(_ child: AsyncRequest) {
            lock.lock()
            children.append(child)
            let cancel = cancelled
            lock.unlock()
            if cancel { child.cancel() }
        }

        override func cancel() {
            lock.lock()
            cancelled = true
            let requests = children
            lock.unlock()
            requests.forEach { $0.cancel() }
        }
    }

    public override func refreshJourneyDetailRealtime(context: QueryJourneyDetailContext, trip: Trip, leg: PublicLeg,
                                                     completion: @escaping (HttpRequest, QueryJourneyDetailResult) -> Void) -> AsyncRequest {
        queryJourneyDetail(context: context, completion: completion)
    }

    // MARK: Coach order

    public override func queryWagonSequence(context: QueryWagonSequenceContext,
                                            completion: @escaping (HttpRequest, QueryWagonSequenceResult) -> Void) -> AsyncRequest {
        guard let saved = context as? DbWagonSequenceContext, saved.lineType == "imtakt",
              let path = runPath(saved.lineNumber) else {
            completion(request("trains"), .invalidId)
            return AsyncRequest(task: nil)
        }
        return load(request(path + "/formation"), completion: completion, failure: QueryWagonSequenceResult.failure) { json in
            self.formation(json)
        }
    }

    func formation(_ json: JSON) -> QueryWagonSequenceResult {
        // ImTakt also supplies generic vehicle profiles. Never present these as a real train.
        guard json["source"].string != "profile_default", json["formation","source"].string != "typical",
              json["risEnabled"].boolValue, let coaches = json["coaches"].array, !coaches.isEmpty else { return .invalidId }
        var offset = 0.0
        var sectors = [StationTrackSector]()
        var wagons = [Wagon]()
        for coach in coaches {
            guard let length = coach["lengthM"].double, length > 0 else { return .invalidId }
            let sector = StationTrackSector(sectorName: coach["sector"].stringValue, start: offset, end: offset + length)
            sectors.append(sector)
            offset += length
            wagons.append(Wagon(number: coach["number"].int ?? Int(coach["number"].stringValue), orientation: nil,
                                trackPosition: sector, attributes: [], firstClass: coach["class"].string == "FIRST",
                                secondClass: coach["class"].string == "SECOND", loadFactor: nil, isOpen: true))
        }
        let group = WagonGroup(designation: "", wagons: wagons, destination: nil, lineLabel: json["line"].string)
        let track = StationTrack(trackNumber: nil, start: 0, end: offset, sectors: sectors)
        return .success(wagonSequence: WagonSequence(travelDirection: nil, wagonGroups: [group], track: track))
    }

    public enum TrainType {
        case ICE1, ICE2, ICE3, ICE3BR406, ICE3BR407, ICE3NEOBR408, ICET, ICET_5, ICE4, ICE4_7, ICE4_XXL, IC2BOMBARDIER, IC2STADLER, ICE3EUROPE, ICE3NEOEUROPE, ICE3PRIDE, ICE4GERMANY, ICE4HANDBALL, ICE4FOOTBALL
        
        public static func parse(from vehicleNumber: String) -> TrainType? {
            if vehicleNumber.hasPrefix("ICE0304") {
                return .ICE3PRIDE
            }
            if vehicleNumber.hasPrefix("ICE4601") {
                return .ICE3EUROPE
            }
            if vehicleNumber.hasPrefix("ICE8029") {
                return .ICE3NEOEUROPE
            }
            if vehicleNumber.hasPrefix("ICE9457") {
                return .ICE4GERMANY
            }
            if vehicleNumber.hasPrefix("ICE9201") {
                return .ICE4HANDBALL
            }
            if vehicleNumber.hasPrefix("ICE9212") {
                return .ICE4FOOTBALL
            }
            if vehicleNumber.hasPrefix("ICE01") {
                return .ICE1
            }
            if vehicleNumber.hasPrefix("ICE90") {
                return .ICE4
            }
            if vehicleNumber.hasPrefix("ICE92") {
                return .ICE4_7
            }
            if vehicleNumber.hasPrefix("ICE94") || vehicleNumber.hasPrefix("ICE950") {
                return .ICE4_XXL
            }
            if vehicleNumber.hasPrefix("ICK41") {
                return .IC2STADLER
            }
            if vehicleNumber.hasPrefix("ICE11") {
                return .ICET
            }
            if vehicleNumber.hasPrefix("ICE15") {
                return .ICET_5
            }
            if vehicleNumber.hasPrefix("ICE47") {
                return .ICE3BR407
            }
            if vehicleNumber.hasPrefix("ICE46") {
                return .ICE3BR406
            }
            if vehicleNumber.hasPrefix("ICE03") {
                return .ICE3
            }
            if vehicleNumber.hasPrefix("ICE02") {
                return .ICE2
            }
            if vehicleNumber.hasPrefix("ICD28") || vehicleNumber.hasPrefix("ICD48") {
                return .IC2BOMBARDIER
            }
            if vehicleNumber.hasPrefix("ICE80") {
                return .ICE3NEOBR408
            }
            return nil
        }
    }
    
    public class Context: QueryTripsContext {
        
        public override class var supportsSecureCoding: Bool { return true }
        
        public override var canQueryEarlier: Bool { return earlierContext != nil }
        public override var canQueryLater: Bool { return laterContext != nil }
        
        public let from: Location
        public let via: Location?
        public let to: Location
        public let date: Date
        public let departure: Bool
        public let laterContext: String?
        public let earlierContext: String?
        public let tripOptions: TripOptions
        
        init(from: Location, via: Location?, to: Location, date: Date, departure: Bool, laterContext: String?, earlierContext: String?, tripOptions: TripOptions) {
            self.from = from
            self.via = via
            self.to = to
            self.date = date
            self.departure = departure
            self.laterContext = laterContext
            self.earlierContext = earlierContext
            self.tripOptions = tripOptions
            super.init()
        }
        
        public required convenience init?(coder aDecoder: NSCoder) {
            guard
                let from = aDecoder.decodeObject(of: Location.self, forKey: PropertyKey.from),
                let to = aDecoder.decodeObject(of: Location.self, forKey: PropertyKey.to),
                let date = aDecoder.decodeObject(of: NSDate.self, forKey: PropertyKey.date) as Date?,
                let tripOptions = aDecoder.decodeObject(of: TripOptions.self, forKey: PropertyKey.tripOptions)
                else {
                    return nil
            }
            let departure = aDecoder.decodeBool(forKey: PropertyKey.departure)
            let via = aDecoder.decodeObject(of: Location.self, forKey: PropertyKey.via)
            let laterContext = aDecoder.decodeObject(of: NSString.self, forKey: PropertyKey.laterContext) as String?
            let earlierContext = aDecoder.decodeObject(of: NSString.self, forKey: PropertyKey.earlierContext) as String?
            
            self.init(from: from, via: via, to: to, date: date, departure: departure, laterContext: laterContext, earlierContext: earlierContext, tripOptions: tripOptions)
        }
        
        public override func encode(with aCoder: NSCoder) {
            aCoder.encode(from, forKey: PropertyKey.from)
            aCoder.encode(via, forKey: PropertyKey.via)
            aCoder.encode(to, forKey: PropertyKey.to)
            aCoder.encode(date, forKey: PropertyKey.date)
            aCoder.encode(departure, forKey: PropertyKey.departure)
            aCoder.encode(earlierContext, forKey: PropertyKey.earlierContext)
            aCoder.encode(laterContext, forKey: PropertyKey.laterContext)
            aCoder.encode(tripOptions, forKey: PropertyKey.tripOptions)
        }
        
        struct PropertyKey {
            static let from = "from"
            static let via = "via"
            static let to = "to"
            static let date = "date"
            static let departure = "dep"
            static let laterContext = "laterContext"
            static let earlierContext = "earlierContext"
            static let tripOptions = "tripOptions"
        }
        
    }
    
}

public class DbWagonSequenceContext: QueryWagonSequenceContext {
    
    public override class var supportsSecureCoding: Bool { return true }
    
    let time: Date
    let lineType: String
    let lineNumber: String
    let locationId: String
    
    public init(time: Date, lineType: String, lineNumber: String, locationId: String) {
        self.time = time
        self.lineType = lineType
        self.lineNumber = lineNumber
        self.locationId = locationId
        super.init()
    }
    
    required convenience init?(coder aDecoder: NSCoder) {
        guard
            let time = aDecoder.decodeObject(of: NSDate.self, forKey: PropertyKey.time) as Date?,
            let lineType = aDecoder.decodeObject(of: NSString.self, forKey: PropertyKey.lineType) as String?,
            let lineNumber = aDecoder.decodeObject(of: NSString.self, forKey: PropertyKey.lineNumber) as String?,
            let locationId = aDecoder.decodeObject(of: NSString.self, forKey: PropertyKey.locationId) as String?
        else { return nil }
        self.init(time: time, lineType: lineType, lineNumber: lineNumber, locationId: locationId)
    }
    
    public override func encode(with aCoder: NSCoder) {
        aCoder.encode(time, forKey: PropertyKey.time)
        aCoder.encode(lineType, forKey: PropertyKey.lineType)
        aCoder.encode(lineNumber, forKey: PropertyKey.lineNumber)
        aCoder.encode(locationId, forKey: PropertyKey.locationId)
    }
    
    struct PropertyKey {
        static let time = "time"
        static let lineType = "lineType"
        static let lineNumber = "lineNumber"
        static let locationId = "locationId"
    }
}

public class DbJourneyContext: QueryJourneyDetailContext {
    
    public override class var supportsSecureCoding: Bool { return true }
    
    public let journeyId: String
    // Preserve the selected historical ID for Bahnfinder's favourite and stop highlighting.
    fileprivate var savedStationID: String?
    fileprivate var imTaktStationID: String?
    
    public init(journeyId: String) {
        self.journeyId = journeyId
        super.init()
    }
    
    required convenience init?(coder aDecoder: NSCoder) {
        guard let journeyId = aDecoder.decodeObject(of: NSString.self, forKey: PropertyKey.journeyId) as String? else { return nil }
        self.init(journeyId: journeyId)
        if aDecoder.containsValue(forKey: "savedStationID"), aDecoder.containsValue(forKey: "imTaktStationID") {
            savedStationID = aDecoder.decodeObject(of: NSString.self, forKey: "savedStationID") as String?
            imTaktStationID = aDecoder.decodeObject(of: NSString.self, forKey: "imTaktStationID") as String?
        }
    }
    
    public override func encode(with aCoder: NSCoder) {
        aCoder.encode(journeyId, forKey: PropertyKey.journeyId)
        if let original = savedStationID, let resolved = imTaktStationID {
            aCoder.encode(original, forKey: "savedStationID")
            aCoder.encode(resolved, forKey: "imTaktStationID")
        }
    }
    
    struct PropertyKey {
        
        static let journeyId = "journeyId"
        
    }
}

public class DbRefreshTripContext: RefreshTripContext {
    
    public override class var supportsSecureCoding: Bool { return true }
    
    public let contextRecon: String
    
    init(contextRecon: String) {
        self.contextRecon = contextRecon
        super.init()
    }
    
    required convenience init?(coder aDecoder: NSCoder) {
        guard let contextRecon = aDecoder.decodeObject(of: NSString.self, forKey: PropertyKey.contextRecon) as String? else { return nil }
        self.init(contextRecon: contextRecon)
    }
    
    public override func encode(with aCoder: NSCoder) {
        aCoder.encode(contextRecon, forKey: PropertyKey.contextRecon)
    }
    
    struct PropertyKey {
        
        static let contextRecon = "contextRecon"
        
    }
    
}
