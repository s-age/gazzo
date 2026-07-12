import Foundation
import Testing
@testable import Infrastructure

// The FLUX auto-fit budget formula: min(75% of RAM, RAM − 6 GiB), floored at
// 4 GiB. The table pins the two arms and the floor — the 16 GB row is the
// machine that watchdog-panicked on 2026-07-06: 10 GiB is the measured sweet
// spot (every phase Metal-resident via time-share, 21.5 s/it, ~7.3 GB peak)
// and stays under that device's 12.4 GiB Metal working-set ceiling.

private let gib: UInt64 = 1_073_741_824

@Test(arguments: [
    (ram: UInt64(8), expected: 4),    // floor: RAM − 6 = 2 → 4
    (ram: UInt64(16), expected: 10),  // RAM − 6 arm bites (75% would be 12)
    (ram: UInt64(24), expected: 18),  // the arms meet (both 18)
    (ram: UInt64(32), expected: 24),  // 75% arm bites (RAM − 6 = 26)
    (ram: UInt64(64), expected: 48),  // 75% arm
    (ram: UInt64(128), expected: 96), // 75% arm
])
func metalBudgetFollowsTheFormula(ram: UInt64, expected: Int) {
    #expect(ImageGenMemoryBudget.metalBudgetGiB(physicalMemoryBytes: ram * gib) == expected)
}
