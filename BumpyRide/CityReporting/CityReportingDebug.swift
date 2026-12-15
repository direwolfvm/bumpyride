import SwiftUI

// v2.4 R1: Debug-only. Opens one city-reporting screen at launch so it can
// be rendered and screenshotted in the simulator without tapping through
// Settings:
//
//   SIMCTL_CHILD_BUMPYRIDE_CITY_SCREEN=settings|signin|editor|picker|reports|ride
//
// Same idea as IntroView's BUMPYRIDE_INTRO_STEP. In Release this modifier
// does nothing and the environment is never read.
struct CityReportingDebugCover: ViewModifier {
    let store: CityReportStore
    let settings: AppSettings

    #if DEBUG
    @State private var screen = ProcessInfo.processInfo.environment["BUMPYRIDE_CITY_SCREEN"]

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: Binding(get: { screen != nil }, set: { if !$0 { screen = nil } })) {
            if let provider = store.providers.first {
                switch screen {
                case "signin":
                    CityProviderSignInSheet(provider: provider) { _ in }
                case "editor":
                    CityReportSetupEditor(
                        store: store, provider: provider, customKinds: settings.customEventKinds,
                        setup: store.setups.first ?? CityReportSetup(providerID: provider.descriptor.id, serviceCode: "", serviceName: ""),
                        isNew: store.setups.isEmpty)
                case "picker":
                    NavigationStack {
                        CityServicePicker(provider: provider,
                                          hints: (store.setups.first?.triggers ?? [.custom(kind: "Scooter")]).map(\.searchHints),
                                          selected: store.setups.first?.serviceCode ?? "") { _ in }
                    }
                case "reports":
                    NavigationStack { CityReportsListView(store: store) }
                case "ride":
                    // The two pieces that live on the ride screen, with
                    // whatever reports are on file.
                    ScrollView {
                        VStack(spacing: 12) {
                            ForEach(store.drafts.filter { $0.state != .dismissed }.prefix(4)) { draft in
                                CityReportOfferBanner(store: store, draft: draft)
                            }
                            CityReportsCard(store: store, eventIDs: Set(store.drafts.map(\.eventID)))
                        }
                        .padding()
                    }
                default:
                    NavigationStack { CityReportingSettingsView(store: store, settings: settings) }
                }
            }
        }
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}
