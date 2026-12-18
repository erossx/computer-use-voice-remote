import Foundation

/// Require sustained input so an isolated click does not restart the timeout.
/// Durations come from mono PCM frame counts rather than callback frequency.
struct InputActivity {
    private var sustained: Double = 0
    private var lastPacket: Double?

    mutating func observe(rms: Float, seconds: Double, now: Double) -> Bool {
        if let lastPacket, now - lastPacket > 0.25 { sustained = 0 }
        lastPacket = now
        guard rms.isFinite, rms >= 0.004, seconds > 0 else {
            sustained = 0
            return false
        }
        sustained += seconds
        return sustained >= 0.06
    }
}

/// One deadline per listening session. No audio or wall-clock timestamps are saved.
struct SilenceTimeout {
    private var deadline: Double?
    private var duration: Double = 20
    private var activity = InputActivity()

    mutating func start(now: Double, seconds: Int = UserDefaults.standard.integer(forKey: "silenceSeconds")) {
        duration = [10, 20, 30].contains(seconds) ? Double(seconds) : 20
        deadline = now + duration
        activity = InputActivity()
    }

    // Keep the last speech time when a user changes the duration mid-session.
    mutating func changeDuration(_ seconds: Int) {
        guard let deadline, [10,20,30].contains(seconds) else { return }
        self.deadline = deadline - duration + Double(seconds)
        duration = Double(seconds)
    }

    mutating func observe(rms: Float, seconds: Double, now: Double) {
        if activity.observe(rms: rms, seconds: seconds, now: now) { heardSound(now: now) }
    }

    mutating func heardSound(now: Double) {
        guard let deadline, now < deadline else { return }
        self.deadline = now + duration
    }

    mutating func expired(now: Double) -> Bool {
        guard let deadline, now >= deadline else { return false }
        self.deadline = nil
        return true
    }
}
