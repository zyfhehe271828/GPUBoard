import SwiftUI

@main
@MainActor
struct GPUBoardApp: App {
    @StateObject private var store = DashboardStore()

    var body: some Scene {
        WindowGroup {
            DashboardView(store: store)
        }
    }
}
