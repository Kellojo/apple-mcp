import AppKit
import Contacts
import CoreLocation
import EventKit
import MapKit

/// Apple Maps lookups through MapKit: place search, geocoding, routes, travel times and map images.
/// Unlike EventKit, every lookup is a request to Apple's servers. Results are cached in memory only.
final class Maps {
    // MARK: Cache (Apple throttles MapKit requests per app)

    private let lock = NSLock()
    private var places: [String: (items: [MKMapItem], at: Date)] = [:]
    private var etas: [String: (eta: ETA, at: Date)] = [:]
    private static let placeTTL: TimeInterval = 24 * 3600
    private static let etaTTL: TimeInterval = 10 * 60
    private static let maxEntries = 500

    private func cachedPlaces(_ key: String) -> [MKMapItem]? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = places[key], Date().timeIntervalSince(hit.at) < Self.placeTTL else { return nil }
        return hit.items
    }

    private func storePlaces(_ key: String, _ items: [MKMapItem]) {
        lock.lock(); defer { lock.unlock() }
        if places.count >= Self.maxEntries { places.removeAll() }
        places[key] = (items, Date())
    }

    private func cachedETA(_ key: String) -> ETA? {
        lock.lock(); defer { lock.unlock() }
        guard let hit = etas[key], Date().timeIntervalSince(hit.at) < Self.etaTTL else { return nil }
        return hit.eta
    }

    private func storeETA(_ key: String, _ eta: ETA) {
        lock.lock(); defer { lock.unlock() }
        if etas.count >= Self.maxEntries { etas.removeAll() }
        etas[key] = (eta, Date())
    }

    // MARK: Places

    /// Parses coordinates written as "52.5163,13.3777".
    static func coordinate(_ text: String) -> CLLocationCoordinate2D? {
        let parts = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]),
              (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// Searches Apple Maps for places and/or addresses, optionally biased towards a region.
    func search(_ query: String, near: CLLocationCoordinate2D? = nil, radiusMeters: Double = 5000,
                types: MKLocalSearch.ResultType = [.pointOfInterest, .address]) async throws -> [MKMapItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ToolError("Empty place query") }
        let region = near.map { String(format: "@%.3f,%.3f/%.0f", $0.latitude, $0.longitude, radiusMeters) } ?? ""
        let key = "\(types.rawValue):\(trimmed.lowercased())\(region)"
        if let hit = cachedPlaces(key) { return hit }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = trimmed
        request.resultTypes = types
        if let near {
            request.region = MKCoordinateRegion(center: near, latitudinalMeters: radiusMeters * 2, longitudinalMeters: radiusMeters * 2)
        }
        let items: [MKMapItem]
        do {
            items = try await MKLocalSearch(request: request).start().mapItems
        } catch let error as MKError where error.code == .placemarkNotFound {
            items = []
        } catch {
            throw Self.friendly(error)
        }
        storePlaces(key, items)
        return items
    }

    /// Candidates for a place query, best first. Address lookup favors matches near this Mac, so
    /// "Potsdamer Platz, Berlin" can land on a street in a village called Berlin next door. Places
    /// (points of interest) don't have that problem, so they come first unless the query has a
    /// house number. With `all: false` it stops as soon as the preferred kind has a match.
    func lookup(_ query: String, near: CLLocationCoordinate2D? = nil, all: Bool = true) async throws -> [MKMapItem] {
        let hasNumber = query.rangeOfCharacter(from: .decimalDigits) != nil
        let order: [MKLocalSearch.ResultType] = hasNumber ? [.address, .pointOfInterest] : [.pointOfInterest, .address]
        var out: [MKMapItem] = []
        for types in order {
            for item in try await search(query, near: near, types: types) {
                let c = Self.coordinate(of: item)
                let duplicate = out.contains {
                    let o = Self.coordinate(of: $0)
                    return CLLocation(latitude: o.latitude, longitude: o.longitude).distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude)) < 50
                }
                if !duplicate { out.append(item) }
            }
            if !all && !out.isEmpty { break }
        }
        return out
    }

    /// Turns an address, place name or "lat,lon" into a single map item.
    func resolve(_ place: String, near: CLLocationCoordinate2D? = nil) async throws -> MKMapItem {
        if let c = Self.coordinate(place) { return Self.item(at: c, name: nil) }
        guard let item = try await lookup(place, near: near, all: false).first else {
            throw ToolError("Apple Maps found nothing for '\(place)'. Try a full address or \"lat,lon\" coordinates.")
        }
        return item
    }

    func reverseGeocode(_ c: CLLocationCoordinate2D) async throws -> [MKMapItem] {
        let key = String(format: "rev:%.5f,%.5f", c.latitude, c.longitude)
        if let hit = cachedPlaces(key) { return hit }
        let location = CLLocation(latitude: c.latitude, longitude: c.longitude)
        let items: [MKMapItem]
        do {
            if #available(macOS 26, *) {
                guard let request = MKReverseGeocodingRequest(location: location) else { throw ToolError("Invalid coordinates") }
                items = try await request.mapItems
            } else {
                items = try await CLGeocoder().reverseGeocodeLocation(location).map { MKMapItem(placemark: MKPlacemark(placemark: $0)) }
            }
        } catch let error as ToolError {
            throw error
        } catch {
            throw Self.friendly(error)
        }
        storePlaces(key, items)
        return items
    }

    // MARK: Routes

    struct ETA {
        let seconds: TimeInterval
        let meters: CLLocationDistance
        let departure: Date
        let arrival: Date
    }

    static func transportType(_ value: String?) throws -> MKDirectionsTransportType {
        switch value ?? "automobile" {
        case "automobile", "driving", "car": return .automobile
        case "walking": return .walking
        case "transit": return .transit
        case "cycling": return .cycling
        default: throw ToolError("transport must be one of: automobile, walking, cycling, transit")
        }
    }

    private static func request(from: MKMapItem, to: MKMapItem, transport: MKDirectionsTransportType, departAt: Date?, arriveBy: Date?) -> MKDirections.Request {
        let request = MKDirections.Request()
        request.source = from
        request.destination = to
        request.transportType = transport
        if let arriveBy { request.arrivalDate = arriveBy } else if let departAt { request.departureDate = departAt }
        return request
    }

    /// Travel time between two places. With `arriveBy`, departure is counted back from the arrival time.
    func eta(from: MKMapItem, to: MKMapItem, transport: MKDirectionsTransportType, departAt: Date?, arriveBy: Date?) async throws -> ETA {
        let a = Self.coordinate(of: from), b = Self.coordinate(of: to)
        let when = (arriveBy ?? departAt).map { Int($0.timeIntervalSince1970 / 300) } ?? Int(Date().timeIntervalSince1970 / 300)
        let key = String(format: "%.5f,%.5f>%.5f,%.5f/%lu/%@%d", a.latitude, a.longitude, b.latitude, b.longitude, transport.rawValue, arriveBy == nil ? "d" : "a", when)
        if let hit = cachedETA(key) { return hit }

        let response: MKDirections.ETAResponse
        do {
            response = try await MKDirections(request: Self.request(from: from, to: to, transport: transport, departAt: departAt, arriveBy: arriveBy)).calculateETA()
        } catch {
            throw Self.friendly(error)
        }
        let eta: ETA
        if let arriveBy {
            eta = ETA(seconds: response.expectedTravelTime, meters: response.distance, departure: arriveBy.addingTimeInterval(-response.expectedTravelTime), arrival: arriveBy)
        } else {
            eta = ETA(seconds: response.expectedTravelTime, meters: response.distance, departure: response.expectedDepartureDate, arrival: response.expectedArrivalDate)
        }
        storeETA(key, eta)
        return eta
    }

    func routes(from: MKMapItem, to: MKMapItem, transport: MKDirectionsTransportType, departAt: Date?, arriveBy: Date?, alternatives: Bool) async throws -> [MKRoute] {
        let request = Self.request(from: from, to: to, transport: transport, departAt: departAt, arriveBy: arriveBy)
        request.requestsAlternateRoutes = alternatives
        do {
            return try await MKDirections(request: request).calculate().routes
        } catch {
            if transport == .transit {
                throw ToolError("Apple Maps doesn't give apps step-by-step transit routes here. Use get_eta with transport \"transit\" for the travel time. (\(Self.friendly(error)))")
            }
            throw Self.friendly(error)
        }
    }

    // MARK: Map images

    struct Pin { let coordinate: CLLocationCoordinate2D; let label: String }

    /// Renders a map with numbered pins and an optional route line, returned as JPEG data.
    func snapshot(center: CLLocationCoordinate2D?, pins: [Pin], route: MKPolyline?, spanMeters: Double?, width: Int, height: Int, style: String, dark: Bool) async throws -> Data {
        let options = MKMapSnapshotter.Options()
        options.size = NSSize(width: width, height: height)
        options.mapRect = Self.visibleRect(center: center, pins: pins.map(\.coordinate), route: route, spanMeters: spanMeters, aspect: Double(width) / Double(height))
        switch style {
        case "standard": options.preferredConfiguration = MKStandardMapConfiguration()
        case "satellite": options.preferredConfiguration = MKImageryMapConfiguration()
        case "hybrid": options.preferredConfiguration = MKHybridMapConfiguration()
        default: throw ToolError("style must be one of: standard, satellite, hybrid")
        }
        options.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

        let snapshot: MKMapSnapshotter.Snapshot
        do {
            snapshot = try await MKMapSnapshotter(options: options).start()
        } catch {
            throw Self.friendly(error)
        }
        guard let base = snapshot.image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw ToolError("Could not render the map image") }

        // Draw at 1x in the requested size. On macOS, snapshot points already use CGContext's bottom-left origin.
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))
        let toContext = { (c: CLLocationCoordinate2D) -> CGPoint in snapshot.point(for: c) }

        if let route, route.pointCount > 1 {
            let points = route.points()
            ctx.beginPath()
            ctx.move(to: toContext(points[0].coordinate))
            for i in 1..<route.pointCount { ctx.addLine(to: toContext(points[i].coordinate)) }
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.9).cgColor)
            ctx.setLineWidth(8)
            ctx.replacePathWithStrokedPath()
            ctx.fillPath()
            ctx.beginPath()
            ctx.move(to: toContext(points[0].coordinate))
            for i in 1..<route.pointCount { ctx.addLine(to: toContext(points[i].coordinate)) }
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(5)
            ctx.strokePath()
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let radius: CGFloat = 12
        for pin in pins {
            let p = toContext(pin.coordinate)
            let circle = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
            ctx.setFillColor(NSColor.systemRed.cgColor)
            ctx.fillEllipse(in: circle)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(2.5)
            ctx.strokeEllipse(in: circle)
            let text = NSAttributedString(string: pin.label, attributes: [
                .font: NSFont.boldSystemFont(ofSize: pin.label.count > 1 ? 11 : 13),
                .foregroundColor: NSColor.white,
            ])
            let size = text.size()
            text.draw(at: CGPoint(x: p.x - size.width / 2, y: p.y - size.height / 2))
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let image = ctx.makeImage(),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { throw ToolError("Could not encode the map image") }
        return jpeg
    }

    /// The map area to show: an explicit span around the center, or everything with some padding,
    /// stretched to the image's aspect ratio so nothing gets cropped.
    private static func visibleRect(center: CLLocationCoordinate2D?, pins: [CLLocationCoordinate2D], route: MKPolyline?, spanMeters: Double?, aspect: Double) -> MKMapRect {
        var rect: MKMapRect
        if let spanMeters, let mid = center ?? pins.first ?? route.map({ MKMapPoint(x: $0.boundingMapRect.midX, y: $0.boundingMapRect.midY).coordinate }) {
            let side = spanMeters * MKMapPointsPerMeterAtLatitude(mid.latitude)
            let p = MKMapPoint(mid)
            rect = MKMapRect(x: p.x - side / 2, y: p.y - side / 2, width: side, height: side)
        } else {
            let all = pins + (center.map { [$0] } ?? [])
            rect = all.reduce(route?.boundingMapRect ?? .null) { r, c in r.union(MKMapRect(origin: MKMapPoint(c), size: MKMapSize(width: 0, height: 0))) }
            let minimum = 1500 * MKMapPointsPerMeterAtLatitude(all.first?.latitude ?? 0)  // ~1.5 km for a single place
            let w = max(rect.width * 1.3, minimum), h = max(rect.height * 1.3, minimum)
            rect = MKMapRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
        }
        if rect.width / rect.height < aspect {
            let w = rect.height * aspect
            rect = MKMapRect(x: rect.midX - w / 2, y: rect.minY, width: w, height: rect.height)
        } else {
            let h = rect.width / aspect
            rect = MKMapRect(x: rect.minX, y: rect.midY - h / 2, width: rect.width, height: h)
        }
        return rect
    }

    // MARK: Map items

    static func item(at c: CLLocationCoordinate2D, name: String?) -> MKMapItem {
        let item: MKMapItem
        if #available(macOS 26, *) {
            item = MKMapItem(location: CLLocation(latitude: c.latitude, longitude: c.longitude), address: nil)
        } else {
            item = MKMapItem(placemark: MKPlacemark(coordinate: c))
        }
        item.name = name
        return item
    }

    static func coordinate(of item: MKMapItem) -> CLLocationCoordinate2D {
        if #available(macOS 26, *) { return item.location.coordinate }
        return item.placemark.coordinate
    }

    static func address(of item: MKMapItem) -> String? {
        if #available(macOS 26, *) {
            return item.addressRepresentations?.fullAddress(includingRegion: true, singleLine: true) ?? item.address?.fullAddress
        }
        guard let postal = item.placemark.postalAddress else { return item.placemark.title }
        return CNPostalAddressFormatter.string(from: postal, style: .mailingAddress)
            .split(separator: "\n").joined(separator: ", ")
    }

    private static func city(of item: MKMapItem) -> String? {
        if #available(macOS 26, *) { return item.addressRepresentations?.cityName }
        return item.placemark.locality
    }

    private static func country(of item: MKMapItem) -> String? {
        if #available(macOS 26, *) { return item.addressRepresentations?.regionName }
        return item.placemark.country
    }

    /// Rounded for output; a decimal number so JSON shows 52.5163, not 52.516300000000001.
    static func round(_ value: Double, _ digits: Int) -> NSDecimalNumber {
        NSDecimalNumber(string: String(format: "%.\(digits)f", value), locale: Locale(identifier: "en_US_POSIX"))
    }

    static func placeInfo(_ item: MKMapItem, from origin: CLLocationCoordinate2D? = nil) -> [String: Any] {
        let c = coordinate(of: item)
        var info: [String: Any] = [
            "name": item.name ?? NSNull(),
            "address": address(of: item) ?? NSNull(),
            "city": city(of: item) ?? NSNull(),
            "country": country(of: item) ?? NSNull(),
            "latitude": round(c.latitude, 6),
            "longitude": round(c.longitude, 6),
            "category": item.pointOfInterestCategory.map { $0.rawValue.replacingOccurrences(of: "MKPOICategory", with: "") } ?? NSNull(),
            "phone": item.phoneNumber ?? NSNull(),
            "url": item.url?.absoluteString ?? NSNull(),
            "timeZone": item.timeZone?.identifier ?? NSNull(),
        ]
        if let origin {
            let meters = CLLocation(latitude: c.latitude, longitude: c.longitude).distance(from: CLLocation(latitude: origin.latitude, longitude: origin.longitude))
            info["distanceKm"] = round(meters / 1000, 2)
        }
        return info
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
        f.unitsStyle = .short
        let rounded = max((seconds / 60).rounded(), 1) * 60  // match the rounded *Minutes fields
        return f.string(from: rounded) ?? "\(Int(rounded / 60)) min"
    }

    static func routeInfo(_ route: MKRoute, steps: Bool) -> [String: Any] {
        var info: [String: Any] = [
            "name": route.name,
            "distanceKm": round(route.distance / 1000, 2),
            "durationMinutes": Int((route.expectedTravelTime / 60).rounded()),
            "duration": duration(route.expectedTravelTime),
            "hasTolls": route.hasTolls,
            "hasHighways": route.hasHighways,
            "advisories": route.advisoryNotices,
        ]
        if steps {
            info["steps"] = route.steps.filter { !$0.instructions.isEmpty }.map { s -> [String: Any] in
                ["instructions": s.instructions, "distanceMeters": Int(s.distance.rounded()), "notice": s.notice ?? NSNull()]
            }
        }
        return info
    }

    /// Video-call links and similar aren't places you can travel to.
    static func isVirtual(_ location: String) -> Bool {
        let l = location.lowercased()
        return ["http://", "https://", "zoom.us", "teams.microsoft", "meet.google", "facetime", "webex"].contains { l.contains($0) }
    }

    static func friendly(_ error: Error) -> Error {
        if error is ToolError { return error }
        if let mk = error as? MKError {
            switch mk.code {
            case .loadingThrottled: return ToolError("Apple Maps is rate-limiting this Mac. Wait a minute and try again.")
            case .placemarkNotFound: return ToolError("Apple Maps couldn't find that place.")
            case .directionsNotFound: return ToolError("Apple Maps has no route between these places for this kind of transport.")
            case .serverFailure: return ToolError("Apple Maps server error (is the Mac online?): \(mk.localizedDescription)")
            default: break
            }
        }
        if let cl = error as? CLError, cl.code == .network {
            return ToolError("Apple Maps is unreachable or rate-limiting this Mac. Check the network, or wait a minute and try again.")
        }
        return ToolError("Apple Maps: \(error.localizedDescription)")
    }
}

// MARK: - Maps × Calendar and Reminders

extension AppleData {
    private func requireMaps() throws -> Maps {
        guard let maps else { throw ToolError("Maps features are turned off (server started with --no-maps).") }
        return maps
    }

    /// Where an event takes place: its stored coordinates, or its location text looked up on Apple Maps.
    func destination(of e: EKEvent) async throws -> MKMapItem {
        let maps = try requireMaps()
        if let geo = e.structuredLocation?.geoLocation {
            return Maps.item(at: geo.coordinate, name: e.structuredLocation?.title ?? e.location)
        }
        guard let text = e.location?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            throw ToolError("Event '\(e.title ?? "")' has no location.")
        }
        guard !Maps.isVirtual(text) else { throw ToolError("Event '\(e.title ?? "")' is an online meeting (\(text)).") }
        return try await maps.resolve(text)
    }

    /// `locationTrigger` argument → .some(alarm), .some(nil) to clear, or nil when not given.
    func locationAlarm(_ args: [String: Any]) async throws -> EKAlarm?? {
        guard let value = args["locationTrigger"] else { return nil }
        if value is NSNull { return .some(nil) }
        guard let spec = value as? [String: Any], let place = spec["place"] as? String, !place.isEmpty else {
            throw ToolError("locationTrigger needs a 'place' (an address, place name or \"lat,lon\")")
        }
        let item = try await requireMaps().resolve(place)
        let location = EKStructuredLocation(mapItem: item)
        location.title = item.name ?? place
        location.radius = (spec["radiusMeters"] as? NSNumber)?.doubleValue ?? 0  // 0 = system default (~100 m)
        let alarm = EKAlarm()
        alarm.structuredLocation = location
        switch spec["on"] as? String ?? "arrive" {
        case "arrive": alarm.proximity = .enter
        case "leave": alarm.proximity = .leave
        default: throw ToolError("locationTrigger.on must be 'arrive' or 'leave'")
        }
        return .some(alarm)
    }

    /// Gives an event's location text coordinates, so Calendar shows a map and can offer travel time.
    /// Lookup failures keep the plain text and are reported, not thrown.
    func geocodeLocation(_ e: EKEvent, _ args: [String: Any]) async -> [String: Any] {
        guard let maps, let text = args["location"] as? String, args["geocodeLocation"] as? Bool ?? true else { return [:] }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Maps.isVirtual(trimmed) else { return [:] }
        do {
            let item = try await maps.resolve(trimmed)
            let location = EKStructuredLocation(mapItem: item)
            location.title = trimmed
            e.structuredLocation = location
            return ["locationMatch": Maps.placeInfo(item)]
        } catch {
            return ["locationNote": "Kept the location as plain text: \(error)"]
        }
    }

    /// Walks through the timed events in a range and checks whether there's enough time to get from each one to the next.
    func scheduleTravel(start: Date, end: Date, calendars: [String]?, transport: MKDirectionsTransportType, origin: String?, buffer: TimeInterval) async throws -> [String: Any] {
        let maps = try requireMaps()
        try await ensureAccess(.event)
        guard end > start else { throw ToolError("end must be after start") }
        guard end.timeIntervalSince(start) <= 14 * 86400 else { throw ToolError("Range may span at most 14 days") }
        store.refreshSourcesIfNecessary()
        let cals = try resolveCalendars(calendars, type: .event)
        let events = store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: cals))
            .filter { !$0.isAllDay && $0.status != .canceled }
            .sorted { $0.startDate < $1.startDate }

        var stops: [(event: EKEvent, place: MKMapItem)] = []
        var skipped: [[String: Any]] = []
        for e in events {
            let text = e.location?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if e.structuredLocation?.geoLocation == nil && (text.isEmpty || Maps.isVirtual(text)) { continue }
            do {
                stops.append((e, try await destination(of: e)))
            } catch {
                skipped.append(["title": e.title ?? "", "start": AppleData.iso(e.startDate), "location": text, "reason": "\(error)"])
            }
        }

        let maxLegs = 25
        var legs: [[String: Any]] = []
        var previous: (title: String, end: Date?, place: MKMapItem)?
        if let origin { previous = (origin, nil, try await maps.resolve(origin)) }
        for stop in stops {
            defer { previous = (stop.event.title ?? "", stop.event.endDate, stop.place) }
            guard let prev = previous else { continue }
            let a = Maps.coordinate(of: prev.place), b = Maps.coordinate(of: stop.place)
            if CLLocation(latitude: a.latitude, longitude: a.longitude).distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude)) < 150 { continue }
            guard legs.count < maxLegs else { break }

            var leg: [String: Any] = [
                "from": prev.title,
                "to": stop.event.title ?? "",
                "toLocation": (stop.event.location ?? Maps.address(of: stop.place)).map { $0 as Any } ?? NSNull(),
                "toStart": AppleData.iso(stop.event.startDate),
            ]
            do {
                // From an origin, count back from the event; between events, leave when the earlier one ends.
                let eta = try await maps.eta(from: prev.place, to: stop.place, transport: transport,
                                             departAt: prev.end, arriveBy: prev.end == nil ? stop.event.startDate : nil)
                leg["travelMinutes"] = Int((eta.seconds / 60).rounded())
                leg["distanceKm"] = Maps.round(eta.meters / 1000, 1)
                if let prevEnd = prev.end {
                    let gap = stop.event.startDate.timeIntervalSince(prevEnd)
                    leg["fromEnd"] = AppleData.iso(prevEnd)
                    leg["gapMinutes"] = Int((gap / 60).rounded())
                    leg["status"] = gap < 0 ? "overlap" : gap < eta.seconds ? "conflict" : gap < eta.seconds + buffer ? "tight" : "ok"
                    if gap < eta.seconds + buffer {
                        leg["lateByMinutes"] = Int(((eta.seconds + buffer - gap) / 60).rounded())
                    }
                } else {
                    leg["leaveBy"] = AppleData.iso(eta.departure.addingTimeInterval(-buffer))
                    leg["status"] = "ok"
                }
            } catch {
                leg["status"] = "unknown"
                leg["error"] = "\(error)"
            }
            legs.append(leg)
        }

        let problems = legs.filter { ["overlap", "conflict", "tight"].contains($0["status"] as? String ?? "") }.count
        var out: [String: Any] = [
            "start": AppleData.iso(start),
            "end": AppleData.iso(end),
            "transport": Tools.transportName(transport),
            "bufferMinutes": Int(buffer / 60),
            "eventsWithLocation": stops.count,
            "legs": legs,
            "problems": problems,
            "skipped": skipped,
        ]
        if legs.count >= maxLegs { out["truncated"] = true; out["hint"] = "Only the first \(maxLegs) trips were checked; use a shorter range." }
        return out
    }
}
