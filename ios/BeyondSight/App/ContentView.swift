import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            MotionRadarView()
                .tabItem {
                    Label("Radar", systemImage: "dot.radiowaves.left.and.right")
                }

            ScanAndMapView()
                .tabItem {
                    Label("Room Map", systemImage: "arkit")
                }

            PhysicsLabView()
                .tabItem {
                    Label("Lab & Sync", systemImage: "waveform.path.ecg")
                }
        }
        .tint(.cyan)
    }
}
