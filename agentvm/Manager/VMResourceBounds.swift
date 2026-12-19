import Virtualization

struct VMResourceBounds: Equatable, Sendable {
    let cpuCount: ClosedRange<Int>
    let memoryGiB: ClosedRange<Int>

    static let gibibyte: UInt64 = 1 << 30
    static let diskGiB = 1...(Int.max >> 30)

    init(minimum: VMResourceMinimum, maximum: VMResourceMinimum) throws {
        let minimumGiB =
            minimum.memoryBytes / Self.gibibyte
            + (minimum.memoryBytes % Self.gibibyte == 0 ? 0 : 1)
        let maximumGiB = maximum.memoryBytes / Self.gibibyte
        guard minimum.cpuCount <= maximum.cpuCount, minimumGiB <= maximumGiB else {
            throw AgentVMError("This Mac cannot provide the required CPU and memory for this VM.")
        }
        cpuCount = minimum.cpuCount...maximum.cpuCount
        memoryGiB = Int(minimumGiB)...Int(maximumGiB)
    }

    @MainActor static func host(minimum: VMResourceMinimum = .init(cpuCount: 0, memoryBytes: 0)) throws -> Self {
        try Self(
            minimum: VMResourceMinimum(
                cpuCount: max(minimum.cpuCount, VZVirtualMachineConfiguration.minimumAllowedCPUCount),
                memoryBytes: max(minimum.memoryBytes, VZVirtualMachineConfiguration.minimumAllowedMemorySize)),
            maximum: VMResourceMinimum(
                cpuCount: VZVirtualMachineConfiguration.maximumAllowedCPUCount,
                memoryBytes: VZVirtualMachineConfiguration.maximumAllowedMemorySize))
    }

    func validate(cpu: Int, memory: Int) throws {
        guard cpuCount.contains(cpu), memoryGiB.contains(memory) else {
            throw AgentVMError(
                "Choose \(cpuCount.lowerBound)–\(cpuCount.upperBound) CPU cores and "
                    + "\(memoryGiB.lowerBound)–\(memoryGiB.upperBound) GiB of memory.")
        }
    }
}
