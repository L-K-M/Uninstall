import AVFoundation
import Foundation

/// Short sound effects for the Uproot bed and the Forgotten wall, synthesized in
/// code so they can be pitched to each root's or tile's size and ship without
/// audio assets or licenses.
///
/// Effects follow the system's "Play user interface sound effects" setting and
/// the app's own View → Sound Effects toggle. The engine starts on first use and
/// stops after a few idle seconds so it never holds the audio device open.
@MainActor
final class SoundBoard {
    static let shared = SoundBoard()
    static let preferenceKey = "uproot.soundEffects"

    enum Effect: Hashable {
        /// Taking hold of an app: a short crunch of soil.
        case grip
        /// A root leaving the soil. 0 is a hairline root, 4 a gigabyte.
        case pop(Int)
        /// An unchosen root snapping loose from the app.
        case snip
        /// A refusal: the app won't come out.
        case thud
        /// The app dropping into the Trash, lid included.
        case swallow
        /// The app settling back into its hole.
        case settle
        /// A root being chosen or released.
        case tick
        /// A broom stroke across the Forgotten wall.
        case sweep
        /// A tile dropping into the pan. 0 is a chip, 4 a slab.
        case land(Int)
        /// A recently used app resisting the broom.
        case nudge
        /// A launched app shaking off its dust.
        case shakeOff
    }

    private let sampleRate = 44_100.0
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var engine: AVAudioEngine?
    private var players: [AVAudioPlayerNode] = []
    private var nextPlayer = 0
    private var buffers: [Effect: AVAudioPCMBuffer] = [:]
    private var idleStop: Task<Void, Never>?

    var isEnabled: Bool {
        let app = UserDefaults.standard.object(forKey: Self.preferenceKey) as? Bool ?? true
        let system = UserDefaults.standard.object(forKey: "com.apple.sound.uiaudio.enabled") as? Int ?? 1
        return app && system != 0
    }

    /// Starts the engine ahead of a gesture so the first pop isn't late.
    func warmUp() {
        guard isEnabled else { return }
        _ = runningEngine()
        scheduleIdleStop()
    }

    func play(_ effect: Effect, volume: Float = 1) {
        guard isEnabled, runningEngine() != nil, !players.isEmpty else { return }
        let player = players[nextPlayer]
        nextPlayer = (nextPlayer + 1) % players.count
        player.volume = volume
        player.scheduleBuffer(buffer(for: effect), at: nil, options: .interrupts)
        if !player.isPlaying { player.play() }
        scheduleIdleStop()
    }

    // MARK: Engine

    private func runningEngine() -> AVAudioEngine? {
        if let engine, engine.isRunning { return engine }
        let engine = engine ?? makeEngine()
        self.engine = engine
        do {
            try engine.start()
        } catch {
            // No output device (or it is busy): stay silent rather than fail.
            return nil
        }
        return engine
    }

    private func makeEngine() -> AVAudioEngine {
        let engine = AVAudioEngine()
        players = (0..<8).map { _ in AVAudioPlayerNode() }
        for player in players {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
        engine.mainMixerNode.outputVolume = 0.55
        engine.prepare()
        return engine
    }

    private func scheduleIdleStop() {
        idleStop?.cancel()
        idleStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            self.players.forEach { $0.stop() }
            self.engine?.stop()
        }
    }

    // MARK: Synthesis

    private func buffer(for effect: Effect) -> AVAudioPCMBuffer {
        if let cached = buffers[effect] { return cached }
        let samples = Self.render(effect, sampleRate: sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
        }
        buffers[effect] = buffer
        return buffer
    }

    /// Renders an effect to mono samples. Deterministic, so every pop of a
    /// given size sounds the same and the app has a consistent voice.
    nonisolated static func render(_ effect: Effect, sampleRate: Double) -> [Float] {
        var random = SeededNoise(seed: 0x5eed)
        func samples(_ seconds: Double, _ body: (Double) -> Double) -> [Float] {
            let count = Int(seconds * sampleRate)
            return (0..<count).map { Float(body(Double($0) / sampleRate)) }
        }
        func envelope(_ t: Double, attack: Double, decay: Double) -> Double {
            (1 - exp(-t * attack)) * exp(-t * decay)
        }

        switch effect {
        case .pop(let size):
            // A hollow "thock": a falling sine for the root, a burst of soil on top.
            let pitches = [1_250.0, 900, 640, 430, 290]
            let base = pitches[min(max(size, 0), pitches.count - 1)]
            var phase = 0.0
            var soil = 0.0
            return samples(0.12) { t in
                phase += 2 * .pi * base * (1 - 0.5 * min(t / 0.06, 1)) / sampleRate
                soil += (random.next() - soil) * 0.22
                return (sin(phase) * envelope(t, attack: 900, decay: 38) + soil * exp(-t * 130) * 0.7) * 0.42
            }

        case .snip:
            var previous = 0.0
            return samples(0.05) { t in
                let noise = random.next()
                let crisp = noise - previous
                previous = noise
                return crisp * exp(-t * 220) * 0.32 + sin(2 * .pi * 2_900 * t) * exp(-t * 170) * 0.2
            }

        case .grip:
            let grains = (0..<7).map { _ in (random.unit() * 0.11, 0.5 + random.unit() * 0.5) }
            var soil = 0.0
            return samples(0.16) { t in
                soil += (random.next() - soil) * 0.3
                let level = grains.reduce(0.0) { sum, grain in
                    let local = t - grain.0
                    return local < 0 ? sum : sum + grain.1 * exp(-local * 160)
                }
                return soil * level * 0.32
            }

        case .thud:
            var soil = 0.0
            return samples(0.24) { t in
                soil += (random.next() - soil) * 0.08
                return (sin(2 * .pi * 82 * t) * envelope(t, attack: 600, decay: 20)
                    + 0.35 * sin(2 * .pi * 164 * t) * exp(-t * 35)
                    + soil * exp(-t * 60) * 0.6) * 0.6
            }

        case .swallow:
            let grains = (0..<14).map { _ in (random.unit() * 0.2, 0.4 + random.unit() * 0.6) }
            var low = 0.0
            var band = 0.0
            return samples(0.44) { t in
                let noise = random.next()
                low += (noise - low) * 0.35
                band += (low - band) * 0.5
                let crumple = grains.reduce(0.0) { sum, grain in
                    let local = t - grain.0
                    return local < 0 ? sum : sum + grain.1 * exp(-local * 90)
                }
                let lid = t < 0.21 ? 0 : sin(2 * .pi * 1_700 * (t - 0.21)) * exp(-(t - 0.21) * 260) * 0.35
                let thump = t < 0.21 ? 0 : sin(2 * .pi * 140 * (t - 0.21)) * exp(-(t - 0.21) * 30) * 0.4
                return ((low - band) * crumple * 0.5 + lid + thump) * 0.5
            }

        case .settle:
            var soil = 0.0
            return samples(0.22) { t in
                soil += (random.next() - soil) * 0.12
                return (sin(2 * .pi * 120 * t) * envelope(t, attack: 400, decay: 28) * 0.5
                    + soil * exp(-t * 30) * 0.45) * 0.5
            }

        case .tick:
            return samples(0.035) { t in sin(2 * .pi * 1_800 * t) * exp(-t * 240) * 0.22 }

        case .sweep:
            // Bristles on a hard surface: band-passed noise that swells and fades.
            var low = 0.0
            var band = 0.0
            return samples(0.22) { t in
                low += (random.next() - low) * 0.55
                band += (low - band) * 0.25
                let swell = sin(.pi * min(t / 0.22, 1))
                return (low - band) * swell * swell * 0.5
            }

        case .land(let size):
            // A small, dry click; bigger apps land lower.
            let pitches = [3_100.0, 2_600, 2_150, 1_750, 1_400]
            let base = pitches[min(max(size, 0), pitches.count - 1)]
            return samples(0.06) { t in
                (sin(2 * .pi * base * t) * exp(-t * 170) * 0.5
                    + sin(2 * .pi * base * 1.53 * t) * exp(-t * 260) * 0.25
                    + random.next() * exp(-t * 600) * 0.25) * 0.5
            }

        case .nudge:
            return samples(0.09) { t in
                (sin(2 * .pi * 210 * t) * envelope(t, attack: 700, decay: 55) * 0.6
                    + random.next() * exp(-t * 300) * 0.1) * 0.5
            }

        case .shakeOff:
            // Dust shaken loose: a soft, airy patter.
            let grains = (0..<18).map { _ in (random.unit() * 0.3, 0.3 + random.unit() * 0.7) }
            var air = 0.0
            return samples(0.42) { t in
                let noise = random.next()
                air += (noise - air) * 0.6
                let patter = grains.reduce(0.0) { sum, grain in
                    let local = t - grain.0
                    return local < 0 ? sum : sum + grain.1 * exp(-local * 120)
                }
                return (noise - air) * (patter * 0.25 + 0.12 * exp(-t * 6)) * 0.5
            }
        }
    }
}

/// A tiny deterministic noise source (xorshift), so synthesized effects are
/// identical on every launch.
private struct SeededNoise {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    /// A value in -1...1.
    mutating func next() -> Double { unit() * 2 - 1 }

    /// A value in 0...1.
    mutating func unit() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state % 1_000_000) / 1_000_000
    }
}
