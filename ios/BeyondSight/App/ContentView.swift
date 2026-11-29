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
                    Label("AR Map", systemImage: "arkit")
                }

            PhysicsLabView()
                .tabItem {
                    Label("Physics Lab", systemImage: "waveform.path.ecg")
                }

            RFFieldExplorerView()
                .tabItem {
                    Label("RF Field", systemImage: "map.fill")
                }
        }
        .tint(.cyan)
    }
}
