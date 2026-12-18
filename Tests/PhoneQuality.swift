import Foundation
import AVFoundation

// Exercise the production converter with synthetic voice-band and high-band tones.
@main struct PhoneQuality {
    static func main() throws {
        for rate in [8000.0,16000,24000,32000,44100,48000] {
            let source = AVAudioFormat(standardFormatWithSampleRate:rate, channels:1)!
            let converter = try VoiceConverter(source:source)
            var pos = 0
            var samples = [Double]()
            let frequency = rate == 48000 ? 14000.0 : 1000.0
            while pos < Int(rate)*2 {
                let n = min([320,1024,480,511][pos % 4],Int(rate)*2-pos)
                let buffer = AVAudioPCMBuffer(pcmFormat:source,frameCapacity:AVAudioFrameCount(n))!
                buffer.frameLength = buffer.frameCapacity
                for i in 0..<n {
                    buffer.floatChannelData![0][i] = Float(0.25*sin(2*Double.pi*frequency*Double(pos+i)/rate))
                }
                guard let out=converter.convert(buffer) else {fatalError("conversion")}
                precondition(out.format.sampleRate==48000 && out.format.channelCount==1)
                for i in 0..<Int(out.frameLength) {samples.append(Double(out.int16ChannelData![0][i])/32768)}
                pos+=n
            }
            precondition(abs(samples.count-96000)<500)
            let part=samples[2400..<93600]
            let n=Double(part.count)
            var x=0.0,y=0.0,total=0.0
            for (i,s) in part.enumerated() {
                let a=Double(i)*2*Double.pi*frequency/48000
                x+=s*sin(a);y+=s*cos(a);total+=s*s
            }
            let amplitude=2*hypot(x,y)/n
            let purity=(x*x+y*y)*2/n/total
            print(Int(rate),samples.count,amplitude,purity)
            precondition((0.24...0.26).contains(amplitude) && purity>0.999)
        }
    }
}
