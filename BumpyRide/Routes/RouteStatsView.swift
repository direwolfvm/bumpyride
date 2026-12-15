import SwiftUI
import Charts
import MapKit

// v2.4 T3: the parts of a route's page that come from bumpyride.me: the
// typical ride, how often things happen, and where along the route.
// Shown only when the server has answered; the rest of the page is the
// phone's own figures and works without it.

struct RouteStatsSections: View {
    let stats: RouteStatsData
    let settings: AppSettings
    @State private var kind: String?

    private var selectedKind: String? { kind ?? stats.defaultKind }

    var body: some View {
        if stats.route.ridesSynced > 0 {
            typical
            events
            along
        }
    }

    // MARK: Typical ride

    @ViewBuilder private var typical: some View {
        if let time = stats.typical.durationSec {
            Section {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 14) {
                    figure(Formatters.duration(time.median), "typical time")
                    figure("\(Formatters.duration(time.p10))–\(Formatters.duration(time.p90))", "most rides")
                    if let speed = stats.typical.speedMps { figure(Formatters.speed(speed), "average speed") }
                }
                .padding(.vertical, 4)
            } header: {
                Text("A typical ride")
            } footer: {
                Text(syncedNote)
            }
        }
    }

    private var syncedNote: String {
        let r = stats.route
        return r.ridesSynced < r.ridesListed
            ? "From bumpyride.me, which has \(r.ridesSynced) of this route's \(r.ridesListed) rides so far. Speed includes stops."
            : "From the \(r.ridesSynced) rides on bumpyride.me. Speed includes stops."
    }

    private func figure(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.headline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: How often

    @ViewBuilder private var events: some View {
        let happened = stats.eventsThatHappened
        if !happened.isEmpty {
            Section {
                ForEach(happened) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Circle().fill(Self.color(for: event.key)).frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(event.label).font(.callout.weight(.medium))
                            Text("\(event.total) on \(event.ridesWith) of \(event.ridesCounted) rides")
                                .font(.caption).foregroundStyle(.secondary)
                            let tags = RouteStatsData.tags(event)
                            if !tags.isEmpty {
                                Text(tags).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if let rate = RouteStatsData.rate(event) {
                            Text(rate).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("What happens on this route")
            } footer: {
                Text(eventsNote(happened))
            }
        }
    }

    private func eventsNote(_ happened: [RouteStatsData.Event]) -> String {
        var note = "Each kind counts only rides recorded since the app could log it."
        if let excluded = happened.first(where: { $0.key == "hard-brake" })?.excluded, excluded > 0 {
            note += " \(excluded) hard brake\(excluded == 1 ? "" : "s") you marked as false alarms \(excluded == 1 ? "is" : "are") left out."
        }
        return note
    }

    static func color(for key: String) -> Color {
        switch key {
        case "hard-brake": .red
        case "close-call": .orange
        default: key.hasPrefix("custom:") ? .teal : .purple
        }
    }

    // MARK: Where

    @ViewBuilder private var along: some View {
        if let along = stats.along, along.bins.count > 1 {
            let kinds = stats.locatedKinds
            let shown = kinds.first { $0.key == selectedKind }
            Section {
                if !kinds.isEmpty {
                    Picker("Show where", selection: Binding(get: { selectedKind ?? "" }, set: { kind = $0 })) {
                        ForEach(kinds) { Text($0.label).tag($0.key) }
                    }
                }
                profile(along, shown)
                    .frame(height: 150)
                    .padding(.vertical, 4)
                map(along, stats.hotspots(for: shown?.key))
                    .frame(height: 300)
                    .listRowInsets(EdgeInsets())
                if let shown {
                    let spots = stats.hotspots(for: shown.key)
                    if spots.isEmpty {
                        Text("No one place stands out for \(shown.label.lowercased()): they're spread along the route.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(Array(spots.enumerated()), id: \.element.id) { i, spot in
                        HStack(spacing: 10) {
                            Text("\(i + 1)").font(.caption.weight(.bold)).foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(Circle().fill(Self.color(for: spot.key)))
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(Formatters.distance(spot.atM)) from the start").font(.callout)
                                if spot.events > spot.rides {
                                    Text("\(spot.events) times in all").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text("\(spot.rides) of \(spot.ridesCounted) rides").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } header: {
                Text("Along the route")
            } footer: {
                Text(alongNote(along, shown))
            }
        }
    }

    private func alongNote(_ along: RouteStatsData.Along, _ shown: RouteStatsData.AlongEvent?) -> String {
        var note = "Bumpiness from start to finish"
        if let n = along.sampleRides, n > 0 { note += ", averaged over the latest \(n) ride\(n == 1 ? "" : "s")" }
        note += "."
        if let shown { note += " Dots mark where \(shown.label.lowercased()) happened, larger where on more rides; numbered places are where it happened on at least two rides." }
        return note
    }

    /// Bumpiness along the route, with the chosen kind of event as dots
    /// along the top.
    private func profile(_ along: RouteStatsData.Along, _ shown: RouteStatsData.AlongEvent?) -> some View {
        let miles = { (m: Double) in m / 1609.344 }
        let top = max(along.bins.compactMap(\.bumpiness).max() ?? 0.5, 0.1)
        let most = Double(shown?.ridesPerBin.max() ?? 1)
        return Chart {
            ForEach(Array(along.bins.enumerated()), id: \.offset) { i, bin in
                if let b = bin.bumpiness {
                    RectangleMark(xStart: .value("From start", miles(bin.atM)), xEnd: .value("To", miles(bin.atM + along.binM)),
                                  yStart: .value("Bumpiness", 0), yEnd: .value("Bumpiness", b))
                        .foregroundStyle(settings.color(for: b))
                }
                if let shown, shown.ridesPerBin[i] > 0 {
                    PointMark(x: .value("From start", miles(bin.atM + along.binM / 2)), y: .value("Bumpiness", top * 1.14))
                        .symbolSize(18 + 90 * Double(shown.ridesPerBin[i]) / max(most, 1))
                        .foregroundStyle(Self.color(for: shown.key).opacity(0.75))
                }
            }
        }
        .chartYScale(domain: 0...(top * 1.25))
        .chartXScale(domain: 0...miles(along.lengthM))
        .chartXAxisLabel("miles from the start")
        .chartYAxisLabel("bumpiness (g)")
    }

    /// The route, coloured by bumpiness, with the places that stand out.
    private func map(_ along: RouteStatsData.Along, _ spots: [RouteStatsData.Hotspot]) -> some View {
        let bins = along.bins
        let line = bins.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
        return Map(initialPosition: .rect(Self.rect(bins)), interactionModes: []) {
            // A dark casing under the coloured line, so green stretches
            // still show against parks and water.
            MapPolyline(coordinates: line).stroke(Color.black.opacity(0.55), lineWidth: 7)
            ForEach(Array(zip(bins, bins.dropFirst()).enumerated()), id: \.offset) { _, pair in
                MapPolyline(coordinates: [CLLocationCoordinate2D(latitude: pair.0.lat, longitude: pair.0.lon),
                                          CLLocationCoordinate2D(latitude: pair.1.lat, longitude: pair.1.lon)])
                    .stroke(pair.0.bumpiness.map { settings.color(for: $0) } ?? Color.gray, lineWidth: 4)
            }
            ForEach(Array(spots.enumerated()), id: \.element.id) { i, spot in
                Annotation("", coordinate: CLLocationCoordinate2D(latitude: spot.lat, longitude: spot.lon)) {
                    Text("\(i + 1)").font(.caption2.weight(.bold)).foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Self.color(for: spot.key)))
                        .overlay(Circle().stroke(.white, lineWidth: 1.5))
                }
            }
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
        .accessibilityLabel("Map of the route")
    }

    private static func rect(_ bins: [RouteStatsData.Bin]) -> MKMapRect {
        var rect = MKMapRect.null
        for bin in bins {
            let p = MKMapPoint(CLLocationCoordinate2D(latitude: bin.lat, longitude: bin.lon))
            rect = rect.union(MKMapRect(x: p.x, y: p.y, width: 0, height: 0))
        }
        // Room around the line, so it doesn't touch the edges.
        let pad = max(rect.width, rect.height) * 0.06 + 200
        return rect.insetBy(dx: -pad, dy: -pad)
    }
}
