import SwiftUI

// v2.4 R1: the pieces of city reporting that show up outside Settings —
// the one-tap offer on the ride screen, and the list of a ride's reports.

/// The offer shown under the Undo banner after a linked report type is
/// logged. One row, one button: a rider should be able to act on it at a
/// glance, or ignore it and find the report waiting after the ride.
struct CityReportOfferBanner: View {
    let store: CityReportStore
    let draft: CityReportDraft

    private var shortName: String {
        store.provider(draft.providerID)?.descriptor.shortName ?? "the city"
    }

    var body: some View {
        HStack(spacing: 12) {
            switch draft.state {
            case .waiting where draft.automatic:
                Image(systemName: "paperplane.fill").foregroundStyle(.teal)
                Text("Sending to \(shortName) shortly")
                    .font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                Button("Don't send") { store.dismiss(draft.id) }
                    .font(.callout.weight(.semibold)).foregroundStyle(.teal)
            case .waiting:
                Image(systemName: "building.columns.fill").foregroundStyle(.teal)
                Text("Report to \(shortName)?")
                    .font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await store.send(draft.id) }
                } label: {
                    Text("Send")
                        .font(.callout.weight(.bold))
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(.teal, in: Capsule())
                        .foregroundStyle(.white)
                }
            case .sending:
                ProgressView().controlSize(.small)
                Text("Sending to \(shortName)…")
                    .font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
            case .sent, .filed:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.teal)
                Text("Sent to \(shortName)")
                    .font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
            case .held, .failed:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text("Not sent yet. It's saved with this ride.")
                    .font(.callout.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                Spacer()
            case .dismissed:
                EmptyView()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.teal.opacity(0.4), lineWidth: 1))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
}

/// One report: what it is, where it stands, and what the rider can do.
struct CityReportRow: View {
    let store: CityReportStore
    let draft: CityReportDraft

    private var provider: (any CityReportProvider)? { store.provider(draft.providerID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(draft.typeLabel).font(.callout.weight(.semibold))
                Spacer()
                Text(draft.timestamp, style: .time).font(.caption).foregroundStyle(.secondary)
            }
            Text(draft.serviceName + (draft.address.map { " · \($0)" } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            status
            if draft.isOpen { actions }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var status: some View {
        switch draft.state {
        case .waiting:
            Label("Not sent", systemImage: "circle.dashed").font(.caption).foregroundStyle(.secondary)
        case .sending:
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Sending…").font(.caption) }
        case .held:
            Label(draft.note ?? "Not sent.", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        case .sent:
            Label("Sent. Waiting for the city's case number.", systemImage: "paperplane.fill")
                .font(.caption).foregroundStyle(.teal)
        case .filed:
            Label(draft.caseNumber.map { "Filed. Case \($0)" } ?? "Filed with the city.", systemImage: "checkmark.seal.fill")
                .font(.caption.weight(.medium)).foregroundStyle(.green)
        case .failed:
            Label(draft.note ?? "The city's form didn't take this one.", systemImage: "xmark.octagon.fill")
                .font(.caption).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .dismissed:
            EmptyView()
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                Task { await store.send(draft.id, acknowledging: draft.needsAcknowledgement) }
            } label: {
                // A warning is answered by this tap and no other; the
                // label says what the tap means.
                Text(draft.needsAcknowledgement ? "Send anyway"
                     : (draft.state == .held ? "Try again" : "Send to \(provider?.descriptor.shortName ?? "the city")"))
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.teal)
            .controlSize(.small)

            Button("Dismiss") { store.dismiss(draft.id) }
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.top, 2)
    }
}

/// A ride's city reports, shown on the ride's summary. Collapses to nothing
/// when the ride has none.
struct CityReportsCard: View {
    let store: CityReportStore
    let eventIDs: Set<UUID>

    var body: some View {
        let drafts = store.drafts(forEvents: eventIDs)
        if !drafts.isEmpty {
            let sendable = drafts.filter { $0.isOpen && !$0.needsAcknowledgement }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("City reports", systemImage: "building.columns.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Spacer()
                    if sendable.count > 1 {
                        Button("Send all \(sendable.count)") {
                            Task { await store.sendAll(sendable.map(\.id)) }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent).tint(.teal).controlSize(.small)
                    }
                }
                ForEach(drafts) { draft in
                    Divider()
                    CityReportRow(store: store, draft: draft)
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .background(Color(.secondarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }
}

/// Every report on this phone, newest first: Settings › City Reporting ›
/// Reports.
struct CityReportsListView: View {
    let store: CityReportStore

    var body: some View {
        let all = store.drafts.filter { $0.state != .dismissed }.sorted { $0.timestamp > $1.timestamp }
        List {
            if all.isEmpty {
                ContentUnavailableView("No reports yet", systemImage: "building.columns",
                    description: Text("Reports appear here when you log a linked report type inside a service's area."))
            } else {
                let open = all.filter(\.isOpen)
                if !open.isEmpty {
                    Section("Waiting on you") {
                        ForEach(open) { CityReportRow(store: store, draft: $0) }
                    }
                }
                let rest = all.filter { !$0.isOpen }
                if !rest.isEmpty {
                    Section("Sent") {
                        ForEach(rest) { CityReportRow(store: store, draft: $0) }
                    }
                }
            }
        }
        .navigationTitle("Reports")
        .navigationBarTitleDisplayMode(.inline)
    }
}
