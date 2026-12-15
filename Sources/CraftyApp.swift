import SwiftUI

@main
struct CraftyApp: App {
    @StateObject private var crafty = CraftyManager()
    /// 0 = podle systému, 1 = světlý, 2 = tmavý
    @AppStorage("appearance") private var appearance = 0

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(crafty)
                .preferredColorScheme(appearance == 1 ? .light : appearance == 2 ? .dark : nil)
        }
    }
}
