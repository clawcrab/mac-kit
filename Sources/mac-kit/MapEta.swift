import Foundation
import CoreLocation
import MapKit

// MARK: - One leg: what is asked and what comes back

struct EtaQuery: Equatable {
    var from: String
    var to: String
    var transport: String = "driving"
    var depart: Date? = nil
}

struct EtaResult {
    let fromItem: MKMapItem
    let toItem: MKMapItem
    let transport: String
    let seconds: TimeInterval
    let meters: CLLocationDistance
    /// Routes fastest first; empty for transit (MapKit gives an ETA only).
    let routes: [MKRoute]
    /// The departure time the estimate is for; nil when it is for now.
    let depart: Date?

    /// predicted: driving, for a departure time ahead. current: driving, leaving now. none: walking, transit.
    var traffic: String {
        guard transport == "driving" else { return "none" }
        return depart == nil ? "current" : "predicted"
    }
}

// MARK: - Parsing (pure)

/// "47.6205, -122.3493" is a coordinate. Both numbers need a decimal point, so "100, 200" stays text.
func parseLatLon(_ text: String) -> CLLocationCoordinate2D? {
    let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        .map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 2, parts.allSatisfy({ $0.contains(".") }),
          let lat = Double(parts[0]), let lon = Double(parts[1]),
          (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon) else { return nil }
    return CLLocationCoordinate2D(latitude: lat, longitude: lon)
}

/// ISO 8601 with a zone ("2027-03-14T09:00:00-07:00", "…Z"), or without one
/// ("2027-03-14T09:00", "2027-03-14 09:00"), which is read in `zone`.
func parseDepart(_ text: String, zone: TimeZone = .current) throws -> Date {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = options
        if let date = iso.date(from: trimmed) { return date }
    }
    // With a zone but no seconds ("…T09:00-07:00"), which ISO8601DateFormatter refuses.
    for format in ["yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd HH:mmXXXXX"] {
        let zoned = DateFormatter()
        zoned.locale = Locale(identifier: "en_US_POSIX")
        zoned.dateFormat = format
        zoned.isLenient = false
        if let date = zoned.date(from: trimmed) { return date }
    }
    for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm"] {
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.timeZone = zone
        local.dateFormat = format
        local.isLenient = false
        if let date = local.date(from: trimmed) { return date }
    }
    throw ToolError("Cannot read departure time \"\(text)\". Use ISO 8601, e.g. 2027-03-14T09:00:00-07:00 or 2027-03-14 09:00 (local time).")
}

/// An optional text argument: absent or null is nil; anything that is not text is refused, never read as the default.
func optionalString(_ value: Any?, _ name: String) throws -> String? {
    guard let value, !(value is NSNull) else { return nil }
    guard let text = value as? String else { throw ToolError("\"\(name)\" must be text") }
    return text
}

let etaBatchLimit = 40

/// The `legs` list of a batch request. A leg that cannot be read is an error for the whole
/// request: nothing has been looked up yet, and the caller should fix the request.
func parseEtaLegs(_ raw: Any?) throws -> [EtaQuery] {
    guard let list = raw as? [Any], !list.isEmpty else {
        throw ToolError("\"legs\" must be a non-empty list of {from, to, transport?, depart?}")
    }
    guard list.count <= etaBatchLimit else {
        throw ToolError("At most \(etaBatchLimit) legs in one request (got \(list.count))")
    }
    return try list.enumerated().map { index, item in
        guard let leg = item as? [String: Any],
              let from = leg["from"] as? String, !from.isEmpty,
              let to = leg["to"] as? String, !to.isEmpty else {
            throw ToolError("legs[\(index)] needs \"from\" and \"to\"")
        }
        let transport: String
        let depart: Date?
        do {
            transport = (try optionalString(leg["transport"], "transport") ?? "driving").lowercased()
            _ = try transportType(from: transport)
            depart = try optionalString(leg["depart"], "depart").map { try parseDepart($0) }
        } catch {
            throw ToolError("legs[\(index)]: \(error)")
        }
        return EtaQuery(from: from, to: to, transport: transport, depart: depart)
    }
}

// MARK: - Formatting (pure)

func isoString(_ date: Date, zone: TimeZone = .current) -> String {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime]
    iso.timeZone = zone
    return iso.string(from: date)
}

/// JSONSerialization writes a Double with 17 digits (47.620519999999999); a decimal number is written as it reads.
func jsonNumber(_ value: Double, places: Int) -> NSDecimalNumber {
    NSDecimalNumber(string: String(format: "%.\(places)f", locale: Locale(identifier: "en_US_POSIX"), value))
}

func etaPlaceJSON(query: String, name: String?, address: String, coordinate: CLLocationCoordinate2D) -> [String: Any] {
    var out: [String: Any] = [
        "query": query,
        "lat": jsonNumber(coordinate.latitude, places: 5),
        "lon": jsonNumber(coordinate.longitude, places: 5),
    ]
    if let name, !name.isEmpty { out["name"] = name }
    if !address.isEmpty { out["address"] = address }
    return out
}

func etaLegJSON(from: [String: Any], to: [String: Any], transport: String, seconds: TimeInterval,
                meters: CLLocationDistance, traffic: String, route: String?, depart: Date?) -> [String: Any] {
    var out: [String: Any] = [
        "ok": true,
        "from": from,
        "to": to,
        "transport": transport,
        "minutes": jsonNumber(seconds / 60, places: 1),
        "miles": jsonNumber(meters / 1609.344, places: 2),
        "traffic": traffic,
    ]
    if let route, !route.isEmpty { out["route"] = route }
    if let depart { out["depart"] = isoString(depart) }
    return out
}

func etaJSONText(_ object: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8) else { return "{\"ok\":false,\"error\":\"could not encode the answer\"}" }
    return text
}

// MARK: - Lookup

/// Places already resolved in this request, so a stop that ends one leg and starts the next is looked up once.
actor PlaceCache {
    private var items: [String: MKMapItem] = [:]
    func item(for query: String) -> MKMapItem? { items[query] }
    func keep(_ item: MKMapItem, for query: String) { items[query] = item }
}

func resolveEndpoint(_ query: String, cache: PlaceCache?) async throws -> MKMapItem {
    if let coordinate = parseLatLon(query) {
        return MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
    }
    if let known = await cache?.item(for: query) { return known }
    let item = try await resolvePlace(query)
    await cache?.keep(item, for: query)
    return item
}

func computeEta(_ query: EtaQuery, cache: PlaceCache? = nil, now: Date = Date()) async throws -> EtaResult {
    let transport = query.transport.lowercased()
    let type = try transportType(from: transport)

    // Sequential resolution (CLGeocoder is rate-limited ~1 req/s).
    let fromItem = try await resolveEndpoint(query.from, cache: cache)
    let toItem = try await resolveEndpoint(query.to, cache: cache)

    let request = MKDirections.Request()
    request.source = fromItem
    request.destination = toItem
    request.transportType = type
    request.requestsAlternateRoutes = true
    // A time already past is the same question as "now"; MapKit has no traffic for the past.
    let depart = query.depart.flatMap { $0 > now.addingTimeInterval(60) ? $0 : nil }
    if let depart { request.departureDate = depart }

    // Transit supports ETA-only (calculateETA), not full route calculation.
    if type == .transit {
        let eta = try await withRetry { try await MKDirections(request: request).calculateETA() }
        return EtaResult(fromItem: fromItem, toItem: toItem, transport: transport, seconds: eta.expectedTravelTime,
                         meters: eta.distance, routes: [], depart: depart)
    }
    let response = try await withRetry { try await MKDirections(request: request).calculate() }
    let routes = response.routes.sorted { $0.expectedTravelTime < $1.expectedTravelTime }
    guard let best = routes.first else {
        throw ToolError("No route found from \"\(query.from)\" to \"\(query.to)\"")
    }
    return EtaResult(fromItem: fromItem, toItem: toItem, transport: transport, seconds: best.expectedTravelTime,
                     meters: best.distance, routes: routes, depart: depart)
}

/// A place asked for by coordinate is shown as that coordinate (MapKit names it "Unknown Location"); any other as before.
func describeEndpoint(_ item: MKMapItem, asked: String) -> String {
    parseLatLon(asked) == nil ? describeMapItem(item) : formatCoordinate(item.placemark.coordinate)
}

func etaJSON(_ result: EtaResult, query: EtaQuery) -> [String: Any] {
    func place(_ item: MKMapItem, _ asked: String) -> [String: Any] {
        etaPlaceJSON(query: asked, name: parseLatLon(asked) == nil ? item.name : nil, address: formatAddress(item.placemark), coordinate: item.placemark.coordinate)
    }
    return etaLegJSON(from: place(result.fromItem, query.from), to: place(result.toItem, query.to), transport: result.transport,
                      seconds: result.seconds, meters: result.meters, traffic: result.traffic,
                      route: result.routes.first?.name, depart: result.depart)
}

/// One leg as JSON text. A failed lookup throws, like the text form.
func etaJSONText(for query: EtaQuery) async throws -> String {
    etaJSONText(etaJSON(try await computeEta(query), query: query))
}

/// What went wrong, in a line: our own message, or the system's short one (never the raw NSError dump).
func etaErrorText(_ error: Error) -> String {
    error is ToolError ? "\(error)" : error.localizedDescription
}

func etaJSONOrError(_ query: EtaQuery, cache: PlaceCache?) async -> [String: Any] {
    do {
        return etaJSON(try await computeEta(query, cache: cache), query: query)
    } catch {
        return ["ok": false, "from": ["query": query.from], "to": ["query": query.to], "error": etaErrorText(error)]
    }
}

/// Legs one after another (MapKit throttles bursts); one bad leg does not stop the rest.
func etaBatchJSONText(_ legs: [EtaQuery]) async -> String {
    let cache = PlaceCache()
    var out: [[String: Any]] = []
    for (index, leg) in legs.enumerated() {
        if index > 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
        out.append(await etaJSONOrError(leg, cache: cache))
    }
    return etaJSONText(["legs": out])
}

func etaText(from: String, to: String, transport: String, depart: Date? = nil) async throws -> String {
    let result = try await computeEta(EtaQuery(from: from, to: to, transport: transport, depart: depart))

    var header = """
    From: \(describeEndpoint(result.fromItem, asked: from))
    To: \(describeEndpoint(result.toItem, asked: to))
    Transport: \(result.transport)
    """
    if let depart = result.depart {
        header += "\nDeparture: \(isoString(depart))"
    }
    let minutes = Int((result.seconds / 60).rounded())

    guard let best = result.routes.first else {
        header += "\nETA: \(minutes) min"
        header += "\nDistance: \(formatDistance(result.meters))"
        header += "\n(Transit supports ETA only — no step-by-step route via MapKit.)"
        return header
    }

    var lines = [header]
    lines.append("Best route: \(best.name)")
    var etaLine = "ETA: \(minutes) min"
    if result.traffic == "current" {
        etaLine += " (includes current traffic)"
    } else if result.traffic == "predicted" {
        etaLine += " (traffic predicted for the departure time)"
    }
    lines.append(etaLine)
    lines.append("Distance: \(formatDistance(best.distance))")

    let steps = best.steps.filter { !$0.instructions.isEmpty }.prefix(4)
    if !steps.isEmpty {
        lines.append("First steps:")
        for (index, step) in steps.enumerated() {
            lines.append("  \(index + 1). \(step.instructions) (\(formatDistance(step.distance)))")
        }
    }

    let alternatives = result.routes.dropFirst()
    if !alternatives.isEmpty {
        lines.append("Alternatives:")
        for route in alternatives {
            let altMinutes = Int((route.expectedTravelTime / 60).rounded())
            lines.append("  - \(route.name): \(altMinutes) min, \(formatDistance(route.distance))")
        }
    }
    return lines.joined(separator: "\n")
}
