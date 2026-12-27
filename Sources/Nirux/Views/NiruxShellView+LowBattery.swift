import Foundation

/// One warning per discharge: plugged in, the Mac may be warned of again.
struct LowBatteryWarning {
    static let lowCharge = 20
    private var isGiven = false

    /// `charge`: in percent, nil unless the Mac runs on its battery.
    mutating func isDue(charge: Int?, workingAgents: Int) -> Bool {
        guard let charge else {
            isGiven = false
            return false
        }
        guard !isGiven, charge <= Self.lowCharge, workingAgents > 0 else { return false }
        isGiven = true
        return true
    }
}

// MARK: - Agents at work on a low battery

extension NiruxShellView {
    /// Called at each change of the power sources.
    func warnOfLowBattery() {
        let (charge, agents) = (sideEffects.batteryCharge(), workingAgentCount())
        guard lowBatteryWarning.isDue(charge: charge, workingAgents: agents), let charge else { return }
        NiruxNotifier.shared.postLowBattery(
            title: "Battery at \(charge)%: \(agents == 1 ? "1 agent is" : "\(agents) agents are") working",
            body: "Plug in your Mac: its sleep would cut their work."
        )
    }
}
