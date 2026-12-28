import SwiftUI

struct ContentView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.up.circle.fill")
                .imageScale(.large)
                .font(.system(size: 40))
                .foregroundStyle(.tint)
            Text("Uprise")
                .font(.title)
        }
        .padding()
        .frame(minWidth: 320, minHeight: 200)
    }
}

#Preview {
    ContentView()
}
