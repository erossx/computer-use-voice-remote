import Foundation

@main struct SilenceTests {
    static func main() {
        for seconds in [10, 20, 30] {
            var timer = SilenceTimeout()
            let end = Double(seconds)
            timer.start(now: 0, seconds: seconds)
            timer.observe(rms: 0.001, seconds: 1, now: 1)
            timer.observe(rms: 0.1, seconds: 0.02, now: 5)
            timer.observe(rms: 0.1, seconds: 0.04, now: 7)
            precondition(!timer.expired(now: end - 0.001))
            precondition(timer.expired(now: end))
            precondition(!timer.expired(now: end + 1))
            timer.start(now: 100, seconds: seconds)
            for i in 1...4 {
                timer.observe(rms: 0.012, seconds: 0.02, now: 105 + Double(i) * 0.02)
            }
            precondition(!timer.expired(now: 105 + end))
            precondition(timer.expired(now: 105.09 + end))
            timer.start(now: 200, seconds: seconds)
            timer.heardSound(now: 201 + end)
            precondition(timer.expired(now: 201 + end))
            print("PASS",seconds,"seconds: silence, isolated noise, speech, no callbacks, no late restart")
        }
        var timer = SilenceTimeout()
        timer.start(now: 0, seconds: 30)
        timer.heardSound(now: 3)
        timer.changeDuration(10)
        precondition(!timer.expired(now: 12.9) && timer.expired(now: 13))
        timer.start(now: 0, seconds: 10)
        timer.changeDuration(30)
        precondition(!timer.expired(now: 10) && timer.expired(now: 30))
        timer.start(now: 0, seconds: 0)
        precondition(!timer.expired(now: 19.99) && timer.expired(now: 20))
    }
}
