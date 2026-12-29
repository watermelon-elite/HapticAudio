import Darwin
import Foundation

enum TrackpadOutput: String, CaseIterable, Identifiable, Sendable {
    case builtIn = "Built-in trackpad"
    case external = "Magic Trackpad"

    var id: Self { self }
}

enum TrackpadError: LocalizedError {
    case frameworkUnavailable
    case noTrackpad(TrackpadOutput)
    case actuationFailed

    var errorDescription: String? {
        switch self {
        case .frameworkUnavailable:
            "This version of macOS doesn’t expose the trackpad motor interface."
        case .noTrackpad(.builtIn):
            "Couldn’t open a built-in Force Touch trackpad."
        case .noTrackpad(.external):
            "Couldn’t open an external trackpad. Connect a Magic Trackpad 2 or newer and try again."
        case .actuationFailed:
            "The trackpad stopped accepting playback. Check the connection and try again."
        }
    }
}

// MultitouchSupport signatures and waveform schema follow NoSpeaker by Cody Collier (MIT).
final class TrackpadMotor {
    private typealias CreateList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias GetDeviceID = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias IsBuiltIn = @convention(c) (UnsafeMutableRawPointer) -> Bool
    private typealias CreateActuator = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    private typealias ActuatorOperation = @convention(c) (CFTypeRef) -> Int32
    private typealias CreateActuation = @convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?
    private typealias Actuate = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32

    private let library: UnsafeMutableRawPointer
    private let deviceList: CFArray
    private let actuator: CFTypeRef
    private let closeActuator: ActuatorOperation
    private let createActuation: CreateActuation
    private let actuate: Actuate

    init(output: TrackpadOutput) throws {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let library = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE) else {
            throw TrackpadError.frameworkUnavailable
        }
        var opened = false
        defer { if !opened { dlclose(library) } }

        guard let createList = Self.symbol("MTDeviceCreateList", in: library, as: CreateList.self),
              let getDeviceID = Self.symbol("MTDeviceGetDeviceID", in: library, as: GetDeviceID.self),
              let isBuiltIn = Self.symbol("MTDeviceIsBuiltIn", in: library, as: IsBuiltIn.self),
              let createActuator = Self.symbol("MTActuatorCreateFromDeviceID", in: library, as: CreateActuator.self),
              let openActuator = Self.symbol("MTActuatorOpen", in: library, as: ActuatorOperation.self),
              let closeActuator = Self.symbol("MTActuatorClose", in: library, as: ActuatorOperation.self),
              let createActuation = Self.symbol("MTActuationCreateFromDictionary", in: library, as: CreateActuation.self),
              let actuate = Self.symbol("MTActuationActuate", in: library, as: Actuate.self) else {
            throw TrackpadError.frameworkUnavailable
        }
        guard let list = createList()?.takeRetainedValue() else { throw TrackpadError.noTrackpad(output) }

        for index in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, index) else { continue }
            let device = UnsafeMutableRawPointer(mutating: raw)
            guard isBuiltIn(device) == (output == .builtIn) else { continue }
            var id: UInt64 = 0
            guard getDeviceID(device, &id) == 0,
                  let actuator = createActuator(id)?.takeRetainedValue(),
                  openActuator(actuator) == 0 else { continue }

            self.library = library
            self.deviceList = list
            self.actuator = actuator
            self.closeActuator = closeActuator
            self.createActuation = createActuation
            self.actuate = actuate
            opened = true
            return
        }
        throw TrackpadError.noTrackpad(output)
    }

    deinit {
        _ = closeActuator(actuator)
        dlclose(library)
    }

    func play(_ frame: HapticFrame, duration: Double, intensity: Float, profile: ToneProfile = ToneProfile()) -> Bool {
        let level = min(1, max(0, frame.level * intensity))
        guard level > 0, duration > 0 else { return true }

        let milliseconds = duration * 1_000
        let adjusted = SIMD4<Float>(
            frame.strengths[0] * profile.gain(at: frame.frequencies[0]),
            frame.strengths[1] * profile.gain(at: frame.frequencies[1]),
            frame.strengths[2] * profile.gain(at: frame.frequencies[2]),
            frame.strengths[3] * profile.gain(at: frame.frequencies[3])
        )
        let total = adjusted.sum()
        guard total > 0 else { return true }
        var tones: [[String: Any]] = []
        for index in 0..<4 where adjusted[index] > 0 {
            tones.append([
                "Type": "Sine",
                "Amplitude": Double(adjusted[index] / total),
                "DurationMS": milliseconds,
                "DelayMS": 0.0,
                "FrequencykHz": Double(frame.frequencies[index]) / 1_000
            ])
        }
        guard !tones.isEmpty else { return true }

        let waveform: [String: Any] = [
            "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": milliseconds],
            "Tones": tones
        ]
        guard let actuation = createActuation(waveform as CFDictionary, 0) else { return false }
        defer { Unmanaged<AnyObject>.fromOpaque(actuation).release() }
        return actuate(actuation, Unmanaged.passUnretained(actuator).toOpaque(), 0, level * min(1, total), 0) == 0
    }

    private static func symbol<T>(_ name: String, in library: UnsafeMutableRawPointer, as type: T.Type) -> T? {
        guard let pointer = dlsym(library, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }
}
