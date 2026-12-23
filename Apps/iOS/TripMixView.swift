import CadenceCore
import CoreLocation
import Foundation
import MapKit
import SwiftUI

/// Builds a walking soundtrack from Cadence's playable library. The route
/// stays in this view; only the estimated duration reaches the music adapter.
@MainActor
struct TripMixView: View {
    let makeMix: @MainActor (Int) async throws -> TripMixResult<Song>
    let playMix: @MainActor ([Song]) async throws -> Void

    private let routing = TripMixRouting()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(makeMix: @escaping @MainActor (Int) async throws -> TripMixResult<Song>,
         playMix: @escaping @MainActor ([Song]) async throws -> Void) {
        self.makeMix = makeMix
        self.playMix = playMix
    }

    @State private var origin = Endpoint()
    @State private var destination = Endpoint()
    @State private var searching: Stop?
    @State private var searchID = UUID()
    @State private var searchTask: Task<Void, Never>?
    @State private var route: TripMixWalkingRoute?
    @State private var result: TripMixResult<Song>?
    @State private var routeError: String?
    @State private var mixError: String?
    @State private var playbackError: String?
    @State private var playbackStarted = false
    @State private var work: Work?
    @State private var workID = UUID()
    @State private var workTask: Task<Void, Never>?
    @FocusState private var focusedStop: Stop?

    private enum Stop: Hashable {
        case origin, destination

        var title: String { self == .origin ? "Starting point" : "Destination" }
        var prompt: String { self == .origin ? "Enter an address or place" : "Where are you headed?" }
        var searchID: String { self == .origin ? "tripMix.origin" : "tripMix.destination" }
        var symbol: String { self == .origin ? "circle.circle" : "mappin.circle.fill" }
    }

    private enum Work: Equatable {
        case route, mix, play
    }

    private struct Endpoint {
        var query = ""
        var selected: TripMixPlace?
        /// nil means the person hasn't performed a search yet.
        var matches: [TripMixPlace]?
        var error: String?
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    hero
                    tripForm
                    if let route {
                        routeCard(route).id("walking-route")
                        mixCard(route).id("built-mix")
                    }
                    privacyNote
                }
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .padding(.bottom, 28)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: route != nil) { _, ready in
                if ready { showSection("walking-route", using: reader) }
            }
            .onChange(of: result?.totalSeconds) { _, duration in
                if duration != nil { showSection("built-mix", using: reader) }
            }
        }
        .foregroundStyle(Palette.ink)
        .background(Palette.paper)
        .navigationTitle("Trip Mix")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            cancelSearch()
            cancelWork()
        }
    }

    private func showSection(_ id: String, using reader: ScrollViewProxy) {
        if reduceMotion { reader.scrollTo(id, anchor: .top) }
        else { withAnimation(.easeInOut(duration: 0.24)) { reader.scrollTo(id, anchor: .top) } }
    }

    private var hero: some View {
        VStack(alignment: .leading, spacing: 11) {
            Label("WALKING SOUNDTRACK", systemImage: "figure.walk")
                .font(.caption2.weight(.bold))
                .tracking(1.6)
            Text("Music for the way there.")
                .font(.system(.largeTitle, design: .serif).weight(.medium))
                .accessibilityAddTraits(.isHeader)
            Text("Find a walking route and make a mix close to its estimated time.")
                .font(.subheadline)
                .foregroundStyle(Palette.ink.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(23)
        .background(Palette.lime, in: RoundedRectangle(cornerRadius: 27))
    }

    private var tripForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionLabel(text: "Your walk")
                .accessibilityAddTraits(.isHeader)
            Label("Searches and directions use Apple Maps. Cadence doesn't request your current location.", systemImage: "location.slash")
                .font(.caption)
                .foregroundStyle(Palette.ink.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
            endpoint(.origin)
            endpoint(.destination)

            Button(action: findRoute) {
                if work == .route {
                    HStack(spacing: 8) {
                        ProgressView().tint(Palette.paper)
                        Text("Finding a walking route…")
                    }
                } else {
                    Label(route == nil ? "Find walking route" : "Recalculate walking route", systemImage: "map")
                }
            }
            .buttonStyle(PrimaryButton())
            .disabled(origin.selected == nil || destination.selected == nil || searching != nil || work != nil)
            .opacity(origin.selected == nil || destination.selected == nil || searching != nil ? 0.56 : 1)
            .accessibilityIdentifier("tripMix.findRoute")

            if let routeError {
                errorNotice(routeError)
            }
        }
    }

    private func endpoint(_ stop: Stop) -> some View {
        let state = endpointState(stop)
        return VStack(alignment: .leading, spacing: 8) {
            Label(stop.title, systemImage: stop.symbol)
                .font(.subheadline.weight(.semibold))

            if let place = state.selected {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(place.name)
                            .font(.subheadline.weight(.semibold))
                        if !place.address.isEmpty, place.address != place.name {
                            Text(place.address)
                                .font(.caption)
                                .foregroundStyle(Palette.ink.opacity(0.7))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    Button("Change") { change(stop) }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 4)
                        .frame(minHeight: 44)
                        .disabled(work == .play)
                        .accessibilityLabel("Change \(stop.title.lowercased())")
                        .accessibilityIdentifier("\(stop.searchID).change")
                }
            } else {
                HStack(spacing: 8) {
                    TextField(stop.prompt, text: queryBinding(stop))
                        .font(.subheadline)
                        .textContentType(.fullStreetAddress)
                        .submitLabel(.search)
                        .focused($focusedStop, equals: stop)
                        .onSubmit { search(stop) }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(Palette.paper, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel(stop.title)
                        .accessibilityIdentifier("\(stop.searchID).query")

                    Button { search(stop) } label: {
                        if searching == stop {
                            ProgressView()
                                .frame(width: 44, height: 44)
                                .accessibilityLabel("Searching")
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.body.weight(.semibold))
                                .frame(width: 44, height: 44)
                        }
                    }
                    .buttonStyle(.plain)
                    .background(Palette.lime, in: RoundedRectangle(cornerRadius: 12))
                    .disabled(!canSearch(stop))
                    .opacity(canSearch(stop) || searching == stop ? 1 : 0.5)
                    .accessibilityLabel("Search for \(stop.title.lowercased())")
                    .accessibilityIdentifier("\(stop.searchID).search")
                }
            }

            if let matches = state.matches, state.selected == nil {
                if matches.isEmpty {
                    Text("No places found. Try including the city or postal code.")
                        .font(.caption)
                        .foregroundStyle(Palette.ink.opacity(0.72))
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(matches) { place in
                            Button { choose(place, for: stop) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "mappin")
                                        .foregroundStyle(Palette.muted)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(place.name)
                                            .font(.subheadline.weight(.medium))
                                        if !place.address.isEmpty, place.address != place.name {
                                            Text(place.address)
                                                .font(.caption)
                                                .foregroundStyle(Palette.ink.opacity(0.68))
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .accessibilityHidden(true)
                                }
                                .frame(minHeight: 44)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 4)
                }
            }

            if let error = state.error {
                errorNotice(error)
            }
        }
        .padding(14)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 18))
    }

    private func routeCard(_ route: TripMixWalkingRoute) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(text: "Walking route")
                .accessibilityAddTraits(.isHeader)

            HStack(alignment: .firstTextBaseline) {
                Label(durationLabel(routeSeconds(route)), systemImage: "figure.walk")
                    .font(.title2.weight(.semibold))
                    .accessibilityIdentifier("tripMix.routeDuration")
                Spacer(minLength: 8)
                Text(Measurement(value: route.distanceMeters, unit: UnitLength.meters).formatted(.measurement(width: .abbreviated, usage: .road)))
                    .font(.subheadline)
                    .foregroundStyle(Palette.ink.opacity(0.72))
            }

            let bounds = route.polyline.boundingMapRect
            let region = bounds.insetBy(dx: -max(bounds.width * 0.19, 300),
                                        dy: -max(bounds.height * 0.19, 300))
            Map(initialPosition: .rect(region), interactionModes: []) {
                MapPolyline(route.polyline)
                    .stroke(Palette.ink, lineWidth: 5)
                Marker("Start", coordinate: route.source.coordinate).tint(Palette.ink)
                Marker("Destination", coordinate: route.destination.coordinate).tint(.green)
            }
            .id("\(route.source.id)|\(route.destination.id)")
            .frame(height: 190)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .accessibilityHidden(true)

            Text("Estimated walking time from Apple Maps. This is a route preview, not turn-by-turn navigation.")
                .font(.caption)
                .foregroundStyle(Palette.ink.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 21))
    }

    private func mixCard(_ route: TripMixWalkingRoute) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionLabel(text: "Your trip mix")
                .accessibilityAddTraits(.isHeader)

            if let result, !result.tracks.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(durationLabel(result.totalSeconds))
                        .font(.system(.title2, design: .serif).weight(.semibold))
                        .accessibilityIdentifier("tripMix.mixDuration")
                    Text(fitLabel(result))
                        .font(.subheadline)
                        .foregroundStyle(Palette.ink.opacity(0.72))
                }

                Button { startPlayback(result.tracks) } label: {
                    if work == .play {
                        HStack(spacing: 8) {
                            ProgressView().tint(Palette.paper)
                            Text("Starting playback…")
                        }
                    } else {
                        Label(playbackStarted ? "Play mix again" : "Play trip mix", systemImage: "play.fill")
                    }
                }
                .buttonStyle(PrimaryButton())
                .disabled(work != nil)
                .accessibilityIdentifier("tripMix.play")

                if playbackStarted {
                    Label("Mix sent to the player.", systemImage: "checkmark.circle")
                        .font(.caption)
                }
                if let playbackError {
                    errorNotice(playbackError)
                }

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(result.tracks.indices, id: \.self) { index in
                        let song = result.tracks[index]
                        if index > 0 { Divider() }
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(index + 1). \(song.title)")
                                    .font(.subheadline.weight(.semibold))
                                Spacer(minLength: 5)
                                Text(song.durationLabel)
                                    .font(.caption.monospacedDigit())
                            }
                            Text(song.subtitle)
                                .font(.caption)
                                .foregroundStyle(Palette.ink.opacity(0.66))
                        }
                        .padding(.vertical, 9)
                    }
                }
            } else {
                if let mixError {
                    errorNotice(mixError)
                } else if result != nil {
                    Text("No playable songs with a known duration were available. Add music to your library or download songs, then try again.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.ink.opacity(0.73))
                } else {
                    Text("Cadence uses playable songs in your library and tries to fit the walk.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.ink.opacity(0.73))
                }

                Button { buildMix(targetSeconds: routeSeconds(route)) } label: {
                    if work == .mix {
                        HStack(spacing: 8) {
                            ProgressView().tint(Palette.paper)
                            Text("Finding a good fit…")
                        }
                    } else {
                        Label(mixError != nil || result != nil ? "Try building the mix again" : "Build trip mix", systemImage: "music.note.list")
                    }
                }
                .buttonStyle(PrimaryButton())
                .disabled(work != nil)
                .accessibilityIdentifier("tripMix.build")
            }
        }
        .padding(18)
        .background(Palette.card, in: RoundedRectangle(cornerRadius: 21))
    }

    private var privacyNote: some View {
        Label("Cadence doesn't save your addresses or share them with your music server. Only the estimated time is used to choose songs.", systemImage: "lock.shield")
            .font(.caption)
            .foregroundStyle(Palette.ink.opacity(0.68))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func errorNotice(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.caption)
            .foregroundStyle(Color(hex: 0x8A3B22))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("tripMix.error")
    }

    private func endpointState(_ stop: Stop) -> Endpoint {
        stop == .origin ? origin : destination
    }

    private func update(_ stop: Stop, _ updateState: (inout Endpoint) -> Void) {
        switch stop {
        case .origin: updateState(&origin)
        case .destination: updateState(&destination)
        }
    }

    private func queryBinding(_ stop: Stop) -> Binding<String> {
        Binding(get: { endpointState(stop).query }, set: { newValue in
            guard newValue != endpointState(stop).query else { return }
            if searching == stop { cancelSearch() }
            update(stop) { state in
                state.query = newValue
                state.matches = nil
                state.error = nil
                state.selected = nil
            }
            invalidateRoute()
        })
    }

    private func canSearch(_ stop: Stop) -> Bool {
        !endpointState(stop).query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && searching == nil
            && work != .play
    }

    private func search(_ stop: Stop) {
        guard canSearch(stop) else { return }
        focusedStop = nil
        let query = endpointState(stop).query.trimmingCharacters(in: .whitespacesAndNewlines)
        let nearby = stop == .destination ? origin.selected : nil
        update(stop) { state in
            state.matches = nil
            state.error = nil
        }
        let id = UUID()
        searchID = id
        searching = stop
        searchTask = Task { @MainActor in
            defer {
                if searchID == id {
                    searching = nil
                    searchTask = nil
                }
            }
            do {
                let matches = try await routing.searchPlaces(matching: query, near: nearby)
                try Task.checkCancellation()
                guard searchID == id else { return }
                update(stop) { $0.matches = matches }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, searchID == id else { return }
                update(stop) {
                    $0.error = (error as? LocalizedError)?.errorDescription
                        ?? "Couldn't search Apple Maps. Check your connection or try a more specific address."
                }
            }
        }
    }

    private func choose(_ place: TripMixPlace, for stop: Stop) {
        focusedStop = nil
        cancelSearch()
        invalidateRoute()
        update(stop) { state in
            state.selected = place
            state.query = place.name
            state.matches = nil
            state.error = nil
        }
    }

    private func change(_ stop: Stop) {
        cancelSearch()
        invalidateRoute()
        update(stop) { state in
            state.selected = nil
            state.matches = nil
            state.error = nil
        }
        focusedStop = stop
    }

    private func findRoute() {
        guard work == nil, let start = origin.selected, let end = destination.selected else { return }
        focusedStop = nil
        guard start != end else {
            routeError = "Choose a different destination from your starting point."
            return
        }
        invalidateRoute()
        run(.route) { id in
            do {
                let value = try await routing.walkingRoute(from: start, to: end)
                try Task.checkCancellation()
                guard workID == id else { return }
                guard value.expectedTravelTime.isFinite, value.expectedTravelTime > 0,
                      value.expectedTravelTime < Double(Int.max / 2) else {
                    routeError = "Apple Maps didn't return a usable walking time for this route."
                    return
                }
                route = value
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, workID == id else { return }
                routeError = (error as? LocalizedError)?.errorDescription
                    ?? "Couldn't find a walking route. Check your connection and try a different starting point or destination."
            }
        }
    }

    private func buildMix(targetSeconds: Int) {
        mixError = nil
        result = nil
        run(.mix) { id in
            do {
                let fitted = try await makeMix(targetSeconds)
                try Task.checkCancellation()
                guard workID == id else { return }
                result = fitted
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, workID == id else { return }
                mixError = (error as? LocalizedError)?.errorDescription
                    ?? "The music library couldn't be loaded. Check your connection and try again."
            }
        }
    }

    private func startPlayback(_ tracks: [Song]) {
        guard !tracks.isEmpty else { return }
        playbackError = nil
        playbackStarted = false
        run(.play) { id in
            do {
                try await playMix(tracks)
                try Task.checkCancellation()
                guard workID == id else { return }
                playbackStarted = true
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, workID == id else { return }
                playbackError = (error as? LocalizedError)?.errorDescription
                    ?? "Couldn't start playback. Check that the songs are still available and try again."
            }
        }
    }

    private func run(_ workType: Work, action: @escaping @MainActor (UUID) async -> Void) {
        guard work == nil else { return }
        let id = UUID()
        workID = id
        work = workType
        workTask = Task { @MainActor in
            await action(id)
            guard workID == id else { return }
            work = nil
            workTask = nil
        }
    }

    private func cancelSearch() {
        searchID = UUID()
        searchTask?.cancel()
        searchTask = nil
        searching = nil
    }

    private func cancelWork() {
        workID = UUID()
        workTask?.cancel()
        workTask = nil
        work = nil
    }

    private func invalidateRoute() {
        cancelWork()
        route = nil
        result = nil
        routeError = nil
        mixError = nil
        playbackError = nil
        playbackStarted = false
    }

    private func routeSeconds(_ route: TripMixWalkingRoute) -> Int {
        max(1, Int(route.expectedTravelTime.rounded()))
    }

    private func fitLabel(_ result: TripMixResult<Song>) -> String {
        let count = result.tracks.count
        let tracks = "\(count) \(count == 1 ? "track" : "tracks")"
        let diff = result.differenceSeconds
        if diff == 0 { return "\(tracks) · Matches the estimated walk" }
        return "\(tracks) · \(durationLabel(abs(diff))) \(diff < 0 ? "shorter" : "longer") than the walk"
    }

    private func durationLabel(_ seconds: Int) -> String {
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        let remainder = seconds % 60
        if hours > 0 { return minutes == 0 ? "\(hours) h" : "\(hours) h \(minutes) min" }
        if minutes == 0 { return "\(remainder) sec" }
        return remainder == 0 ? "\(minutes) min" : "\(minutes) min \(remainder) sec"
    }
}
