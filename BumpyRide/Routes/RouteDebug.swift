import SwiftUI

// v2.4 T1: Debug-only. Opens a route screen at launch so it can be rendered
// and screenshotted in the simulator:
//
//   SIMCTL_CHILD_BUMPYRIDE_ROUTE_SCREEN=list|detail|both|create|ride
//
// `both` is `detail` opened on a pair's two directions together.
//
// Same idea as CityReportingDebugCover. In Release this does nothing.
struct RouteDebugCover: ViewModifier {
    let routes: RouteStore
    let store: RideStore
    let appState: AppState
    let settings: AppSettings
    let webAccount: WebAccount
    let rideScoreCache: RideScoreCache

    #if DEBUG
    @State private var screen = ProcessInfo.processInfo.environment["BUMPYRIDE_ROUTE_SCREEN"]
    @State private var ride: Ride?

    private var covers: Bool { screen == "detail" || screen == "both" || (screen == "create" && ride != nil) }

    func body(content: Content) -> some View {
        content
            .task(id: store.initialLoadComplete) {
                guard store.initialLoadComplete, let screen else { return }
                let busiest = routes.routes.max { $0.rideIDs.count < $1.rideIDs.count }
                switch screen {
                case "list":
                    appState.selectedTab = .saved
                case "ride":
                    if let id = busiest?.rideIDs.first ?? store.rides.first?.id, let full = await store.fullRide(id: id) {
                        appState.open(full)
                    }
                case "create":
                    // A ride that isn't on a route yet, as it would be in use.
                    let assigned = routes.assignedRideIDs
                    if let id = store.rides.first(where: { !assigned.contains($0.id) })?.id {
                        ride = await store.fullRide(id: id)
                    }
                default: break
                }
            }
            .fullScreenCover(isPresented: Binding(get: { covers }, set: { if !$0 { screen = nil } })) {
                if screen == "create", let ride {
                    RouteCreateSheet(ride: ride, routeStore: routes, rideStore: store)
                } else if let route = routes.routes.max(by: { $0.rideIDs.count < $1.rideIDs.count }) {
                    NavigationStack {
                        RouteDetailView(routeID: route.id, routeStore: routes, rideStore: store, appState: appState,
                                        settings: settings, webAccount: webAccount, rideScoreCache: rideScoreCache,
                                        startOnBoth: screen == "both")
                    }
                }
            }
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}
