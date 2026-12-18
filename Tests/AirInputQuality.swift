import Foundation

@main struct AirInputQuality {
    static func main() {
        let voice: [Float] = [-0.5, 0.5, -0.5, 0.5]
        let reading = voice.withUnsafeBufferPointer(AirMeter.measure)
        precondition(reading.peak == 0.5 && reading.rms == 0.5)
        let invalid: [Float] = [.nan, .infinity, -.infinity]
        precondition(invalid.withUnsafeBufferPointer(AirMeter.measure).peak == 0)
        let silence: [Float] = []
        precondition(silence.withUnsafeBufferPointer(AirMeter.measure).rms == 0)
        print("PASS native AirPods meter: level, invalid input and silence")
    }
}
