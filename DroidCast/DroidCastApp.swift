import SwiftUI

@main
struct DroidCastApp: App {
    var body: some Scene {
        WindowGroup {
            DeviceListView()
                .preferredColorScheme(.dark)
        }
    }
}
