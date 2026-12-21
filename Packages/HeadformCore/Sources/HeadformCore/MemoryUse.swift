import Foundation

/// The memory iOS counts against an app's limit (its physical footprint).
public enum MemoryUse {
    private static func info() -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    /// Now, in megabytes.
    public static var currentMB: Double { info().map { Double($0.phys_footprint) / 1_048_576 } ?? 0 }
    /// The most since the app started, in megabytes.
    public static var peakMB: Double { info().map { Double($0.ledger_phys_footprint_peak) / 1_048_576 } ?? 0 }
}
