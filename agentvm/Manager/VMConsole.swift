import SwiftUI
import Virtualization

struct VMConsole: View {
    let machine: VZVirtualMachine
    let stop: () -> Void
    let changeNetwork: (Bool) -> Bool
    @State private var networkConnected: Bool

    init(
        machine: VZVirtualMachine, networkConnected: Bool,
        stop: @escaping () -> Void, changeNetwork: @escaping (Bool) -> Bool
    ) {
        self.machine = machine
        self.stop = stop
        self.changeNetwork = changeNetwork
        _networkConnected = State(initialValue: networkConnected)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button(networkConnected ? "Disconnect Network" : "Connect Network", systemImage: "network") {
                    networkConnected = changeNetwork(!networkConnected)
                }
                Button("Shut Down", systemImage: "power", action: stop)
            }
            .padding(8)
            Divider()
            VirtualMachineDisplay(machine: machine)
        }
    }
}

private struct VirtualMachineDisplay: NSViewRepresentable {
    let machine: VZVirtualMachine

    func makeNSView(context: Context) -> VZVirtualMachineView {
        let view = VZVirtualMachineView()
        view.virtualMachine = machine
        view.capturesSystemKeys = true
        view.automaticallyReconfiguresDisplay = true
        return view
    }

    func updateNSView(_ view: VZVirtualMachineView, context: Context) {}
}
