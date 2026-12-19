import SwiftUI

struct VMConfigurationFields: View {
    let bounds: VMResourceBounds?
    @Binding var cpu: String
    @Binding var memory: String
    @Binding var networkOnStart: Bool

    var body: some View {
        VMResourceField(title: "CPU Cores", bounds: bounds?.cpuCount, text: $cpu)
        VMResourceField(title: "Memory (GiB)", bounds: bounds?.memoryGiB, text: $memory)
        VMStartupNetworkPicker(isConnected: $networkOnStart)
    }
}

struct VMStartupNetworkPicker: View {
    @Binding var isConnected: Bool

    var body: some View {
        Picker("Network on Startup", selection: $isConnected) {
            Text("Connected").tag(true)
            Text("Disconnected").tag(false)
        }
    }
}
