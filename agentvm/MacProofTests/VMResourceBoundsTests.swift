import Foundation
import Testing

@testable import AgentVM

struct VMResourceBoundsTests {
    @MainActor @Test(arguments: [-1, 0, Int.max])
    func invalidSavedMemoryFailsBeforeOpeningHardware(memory: Int) throws {
        let bounds = try VMResourceBounds.host()
        let location = URL(filePath: "/nonexistent-agentvm-hardware-\(UUID())")
        let error = #expect(throws: AgentVMError.self) {
            try VMHardware.configuration(
                directory: location, cpuCount: bounds.cpuCount.lowerBound, memoryGiB: memory,
                networkConnected: false, offersGuestSetup: false, baseDisk: nil)
        }
        #expect(error?.message.contains("GiB of memory") == true)
    }

    @Test func acceptsOnlyWholeGiBWithinBothLimits() throws {
        let bounds = try VMResourceBounds(
            minimum: VMResourceMinimum(cpuCount: 2, memoryBytes: (4 << 30) + 1),
            maximum: VMResourceMinimum(cpuCount: 10, memoryBytes: (16 << 30) + 1))
        #expect(bounds.cpuCount == 2...10)
        #expect(bounds.memoryGiB == 5...16)
        try bounds.validate(cpu: 2, memory: 5)
        try bounds.validate(cpu: 10, memory: 16)
        #expect(throws: AgentVMError.self) { try bounds.validate(cpu: 2, memory: 4) }
        #expect(throws: AgentVMError.self) { try bounds.validate(cpu: 0, memory: 5) }
        #expect(throws: AgentVMError.self) { try bounds.validate(cpu: Int.max, memory: Int.max) }
    }

    @Test func rejectsEmptyRangesEvenAtTheLargestByteCount() {
        #expect(throws: AgentVMError.self) {
            try VMResourceBounds(
                minimum: VMResourceMinimum(cpuCount: 2, memoryBytes: UInt64.max - 1),
                maximum: VMResourceMinimum(cpuCount: 2, memoryBytes: UInt64.max))
        }
        #expect(throws: AgentVMError.self) {
            try VMResourceBounds(
                minimum: VMResourceMinimum(cpuCount: 8, memoryBytes: 4 << 30),
                maximum: VMResourceMinimum(cpuCount: 4, memoryBytes: 8 << 30))
        }
        #expect(VMResourceBounds.diskGiB.contains(Int.max >> 30))
        #expect(!VMResourceBounds.diskGiB.contains(Int.max))
    }
}
