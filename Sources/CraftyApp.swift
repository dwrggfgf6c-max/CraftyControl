import SwiftUI

@main
struct CraftyApp: App {
    @StateObject private var crafty = CraftyManager()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(crafty)
        }
    }
}
