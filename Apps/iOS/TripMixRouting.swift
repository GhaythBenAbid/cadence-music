import Foundation
import CoreLocation
import MapKit

/// An address or place explicitly selected by the listener, not their device location.
struct TripMixPlace: Equatable, Identifiable {
    let id: String
    let name: String
    let address: String
    let coordinate: CLLocationCoordinate2D

    // Keep the selected MapKit item for directions so Apple can route to the place
    // rather than reconstructing an address from its display label.
    fileprivate let mapItem: MKMapItem?

    init(id: String, name: String, address: String, coordinate: CLLocationCoordinate2D) {
        self.init(id: id, name: name, address: address, coordinate: coordinate, mapItem: nil)
    }

    fileprivate init(id: String, name: String, address: String, coordinate: CLLocationCoordinate2D, mapItem: MKMapItem?) {
        self.id = id
        self.name = name
        self.address = address
        self.coordinate = coordinate
        self.mapItem = mapItem
    }

    static func == (lhs: TripMixPlace, rhs: TripMixPlace) -> Bool {
        lhs.id == rhs.id &&
        lhs.name == rhs.name &&
        lhs.address == rhs.address &&
        lhs.coordinate.latitude == rhs.coordinate.latitude &&
        lhs.coordinate.longitude == rhs.coordinate.longitude
    }
}

struct TripMixWalkingRoute {
    let source: TripMixPlace
    let destination: TripMixPlace
    let distanceMeters: Double
    let expectedTravelTime: TimeInterval
    let polyline: MKPolyline
    let coordinates: [CLLocationCoordinate2D]
}

enum TripMixRoutingError: LocalizedError {
    case emptySearch
    case invalidEndpoint
    case identicalEndpoints
    case noWalkingRoute
    case connectionUnavailable
    case temporarilyLimited
    case searchUnavailable
    case directionsUnavailable

    var errorDescription: String? {
        switch self {
        case .emptySearch:
            return "Enter an address, landmark, or place name to search."
        case .invalidEndpoint:
            return "One of those places has no usable location. Pick another search result."
        case .identicalEndpoints:
            return "Start and destination are the same place. Choose a different endpoint."
        case .noWalkingRoute:
            return "Apple Maps found no walking route between those places. Try nearby addresses or landmarks."
        case .connectionUnavailable:
            return "Apple Maps couldn’t be reached. Check your internet connection and try again."
        case .temporarilyLimited:
            return "Apple Maps is limiting requests right now. Wait a moment and try again."
        case .searchUnavailable:
            return "Apple Maps couldn’t search for places right now. Try again."
        case .directionsUnavailable:
            return "Apple Maps couldn’t load walking directions right now. Try again."
        }
    }
}

/// Stateless, on-demand network calls through the Apple MapKit framework.
/// Search sends only the submitted text and the optional selected place's region.
/// Directions sends the two selected places. No device-location access or local history.
struct TripMixRouting {
    @MainActor
    func searchPlaces(matching query: String, near place: TripMixPlace? = nil) async throws -> [TripMixPlace] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TripMixRoutingError.emptySearch }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        request.resultTypes = [.address, .pointOfInterest]
        if let place, Self.isValid(place.coordinate) {
            // The explicitly selected endpoint is only a ranking hint, never
            // a requirement that results lie inside this region.
            request.region = MKCoordinateRegion(
                center: place.coordinate,
                latitudinalMeters: 60_000,
                longitudinalMeters: 60_000
            )
        }

        let search = MKLocalSearch(request: request)
        let response: MKLocalSearch.Response
        do {
            response = try await Self.perform(cancel: { search.cancel() }) {
                try await search.start()
            }
        } catch {
            try Task.checkCancellation()
            if Self.isMapKitError(error, .placemarkNotFound) { return [] }
            throw Self.userFacingError(error, fallback: .searchUnavailable)
        }

        var seen = Set<String>()
        var choices: [TripMixPlace] = []
        for item in response.mapItems {
            guard let candidate = Self.place(from: item), seen.insert(candidate.id).inserted else { continue }
            choices.append(candidate)
            if choices.count == 10 { break }
        }
        return choices
    }

    @MainActor
    func walkingRoute(from source: TripMixPlace, to destination: TripMixPlace) async throws -> TripMixWalkingRoute {
        guard Self.isValid(source.coordinate), Self.isValid(destination.coordinate) else {
            throw TripMixRoutingError.invalidEndpoint
        }

        let separation = MKMapPoint(source.coordinate).distance(to: MKMapPoint(destination.coordinate))
        guard source.id != destination.id, separation >= 0.5 else {
            throw TripMixRoutingError.identicalEndpoints
        }

        let request = MKDirections.Request()
        request.source = Self.item(for: source)
        request.destination = Self.item(for: destination)
        request.transportType = .walking
        request.requestsAlternateRoutes = false

        let directions = MKDirections(request: request)
        let response: MKDirections.Response
        do {
            response = try await Self.perform(cancel: { directions.cancel() }) {
                try await directions.calculate()
            }
        } catch {
            try Task.checkCancellation()
            if Self.isMapKitError(error, .directionsNotFound) ||
                Self.isMapKitError(error, .placemarkNotFound) {
                throw TripMixRoutingError.noWalkingRoute
            }
            throw Self.userFacingError(error, fallback: .directionsUnavailable)
        }

        guard let route = response.routes.first(where: {
            $0.transportType.contains(.walking) &&
            $0.distance.isFinite && $0.distance > 0 &&
            $0.expectedTravelTime.isFinite && $0.expectedTravelTime > 0 &&
            $0.polyline.pointCount > 1
        }) else {
            throw TripMixRoutingError.noWalkingRoute
        }

        let pointCount = route.polyline.pointCount
        var coordinates = Array(repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0), count: pointCount)
        coordinates.withUnsafeMutableBufferPointer { buffer in
            if let first = buffer.baseAddress {
                route.polyline.getCoordinates(first, range: NSRange(location: 0, length: pointCount))
            }
        }

        return TripMixWalkingRoute(
            source: source,
            destination: destination,
            distanceMeters: route.distance,
            expectedTravelTime: route.expectedTravelTime,
            polyline: route.polyline,
            coordinates: coordinates
        )
    }

    @MainActor
    private static func place(from item: MKMapItem) -> TripMixPlace? {
        // The app's iOS 18 SDK baseline uses MKPlacemark. Its replacement APIs
        // were added in the iOS 26 SDK, so don't require that SDK for this feature.
        let placemark = item.placemark
        let coordinate = placemark.coordinate
        guard isValid(coordinate) else { return nil }

        let formattedAddress = nonempty(placemark.title)
        let name = nonempty(item.name) ?? formattedAddress ?? "Unnamed place"
        let locality = [placemark.locality, placemark.administrativeArea, placemark.country]
            .compactMap(nonempty)
            .joined(separator: ", ")
        let address = formattedAddress.flatMap { $0 == name ? nil : $0 } ??
            nonempty(locality) ??
            String(format: "%.5f, %.5f", coordinate.latitude, coordinate.longitude)
        let latitudeKey = Int((coordinate.latitude * 1_000_000).rounded())
        let longitudeKey = Int((coordinate.longitude * 1_000_000).rounded())
        let id = "\(latitudeKey)/\(longitudeKey)/\(name)/\(address)"

        return TripMixPlace(id: id, name: name, address: address, coordinate: coordinate, mapItem: item)
    }

    @MainActor
    private static func item(for place: TripMixPlace) -> MKMapItem {
        if let item = place.mapItem { return item }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: place.coordinate))
        item.name = place.name
        return item
    }

    private static func isValid(_ coordinate: CLLocationCoordinate2D) -> Bool {
        coordinate.latitude.isFinite && coordinate.longitude.isFinite && CLLocationCoordinate2DIsValid(coordinate)
    }

    private static func nonempty(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    private static func isMapKitError(_ error: Error, _ code: MKError.Code) -> Bool {
        let wrapped = error as NSError
        return wrapped.domain == MKErrorDomain && wrapped.code == code.rawValue
    }

    private static func userFacingError(_ error: Error, fallback: TripMixRoutingError) -> Error {
        if error is CancellationError { return error }
        if isMapKitError(error, .loadingThrottled) { return TripMixRoutingError.temporarilyLimited }

        if let error = error as? URLError {
            switch error.code {
            case .cancelled:
                return CancellationError()
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                 .cannotConnectToHost, .dnsLookupFailed, .timedOut, .dataNotAllowed:
                return TripMixRoutingError.connectionUnavailable
            default:
                break
            }
        }
        // Don't surface server diagnostics that might include the submitted query.
        return fallback
    }

    @MainActor
    private static func perform<Response>(
        cancel: @escaping @MainActor () -> Void,
        _ operation: @MainActor () async throws -> Response
    ) async throws -> Response {
        let cancellation = MapKitCancellation(cancel)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let value = try await operation()
            try Task.checkCancellation()
            return value
        } onCancel: {
            Task { @MainActor in cancellation.run() }
        }
    }
}

@MainActor
private final class MapKitCancellation {
    private let action: @MainActor () -> Void

    init(_ action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    func run() {
        action()
    }
}
