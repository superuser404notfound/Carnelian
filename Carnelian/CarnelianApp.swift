import NetBirdKit
import SwiftUI

@main
struct CarnelianApp: App {
    var body: some Scene {
        WindowGroup {
            PlaceholderView()
        }
    }
}

private struct PlaceholderView: View {
    var body: some View {
        Text(verbatim: "Carnelian")
            .font(.largeTitle)
    }
}
