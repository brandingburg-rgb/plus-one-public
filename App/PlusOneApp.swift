import Foundation
import SwiftUI

@main
struct PlusOneApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if NSClassFromString("XCTestCase") != nil &&
                !ProcessInfo.processInfo.arguments.contains("--mock-playback") {
                Color.clear
            } else {
                ContentView()
            }
            #else
            ContentView()
            #endif
        }
    }
}
