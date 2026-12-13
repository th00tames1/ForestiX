import Foundation
import CryptoKit

/// Optional evidence only. These samples never feed the live height estimator.
public struct RawIMUStream: Codable, Sendable {
    public var name: String
    public var source: String
    public var columns: [String]
    public var units: [String]
    public var available: Bool
    public var requestedIntervalSeconds: Double
    public var referenceFrame: String?
}

public struct RawIMUSample: Codable, Sendable {
    public var stream: String
    /// Native decimal representation: seconds on iOS, integer nanoseconds on
    /// Android. Strings preserve native timestamps without JSON integer loss.
    public var timestamp: String
    public var received: String
    public var values: [Double]
}

public struct RawIMUEvent: Codable, Sendable {
    public var event: String
    public var hostTimestamp: String
    public var arTimestamp: String?
    public var cameraPose: [Double]?
    public var note: String?
    public init(event: String, hostTimestamp: String, arTimestamp: String? = nil, cameraPose: [Double]? = nil, note: String? = nil) {
        self.event = event; self.hostTimestamp = hostTimestamp; self.arTimestamp = arTimestamp
        self.cameraPose = cameraPose; self.note = note
    }
}

public struct RawHeightObservation: Codable, Sendable {
    public var arTimestamp: String?
    public var observedHostTimestamp: String
    /// Camera and anchor from ONE native AR frame, not separate advancing reads.
    public var cameraPose: [Double]?
    public var anchorPose: [Double]?
    public var trackingState: String
    public var trackingReason: String?
    public var thermalState: String
    public var deliveredArTimestamp: String?
    public var deliveryHostTimestamp: String?
    public var nativeFrameIntervalSeconds: Double?
    public var anchorTrackingState: String? = nil
    public var poseConvention = "column-major 4x4 camera/anchor to AR world, metres; y up; camera looks along -z"
}

public struct RawInertialAttachment: Codable, Sendable {
    public var file: RawCapturedFile
    public var status: String
    public var sampleCount: Int
    public var observationCount: Int
}

public struct RawInertialRecording: Codable, Sendable {
    public var schema = 1
    public var measurementId: String
    public var platform: String
    public var sensorTimeUnit: String
    public var hostTimeUnit: String
    public var sensorClock: String
    public var hostClock: String
    public var arTimeUnit: String
    public var axes = "device-fixed: x right, y top, z out of screen; independent of display rotation"
    public var includesCameraInInertialSamples = false
    public var streams: [RawIMUStream]
    public var samples: [RawIMUSample]
    public var events: [RawIMUEvent]
    public var observations: [RawHeightObservation]
    public var droppedSamples: Int
    public var capped: Bool
    public var interruptions: Int
    public var maximumDurationSeconds: Double

    public struct StreamStatistics: Codable, Sendable {
        public var count: Int
        public var firstTimestamp: String?
        public var lastTimestamp: String?
        public var meanIntervalSeconds: Double?
        public var maximumGapSeconds: Double?
        public var nonIncreasingTimestamps: Int
    }
    public var streamStatistics: [String: StreamStatistics] {
        let scale = sensorTimeUnit == "nanoseconds" ? 1e-9 : 1.0
        return Dictionary(uniqueKeysWithValues: streams.map { stream in
            var count = 0, positive = 0, nonIncreasing = 0
            var first: String?, last: String?, previous: Double?, maxGap: Double?
            var sum = 0.0
            for row in samples where row.stream == stream.name {
                count += 1
                if first == nil { first = row.timestamp }
                last = row.timestamp
                guard let time = Double(row.timestamp) else { continue }
                if let previous {
                    let interval = (time - previous) * scale
                    if interval > 0 {
                        positive += 1; sum += interval; maxGap = max(maxGap ?? interval, interval)
                    } else if interval <= 0 { nonIncreasing += 1 }
                }
                previous = time
            }
            return (stream.name, StreamStatistics(count: count, firstTimestamp: first,
                lastTimestamp: last, meanIntervalSeconds: positive == 0 ? nil : sum / Double(positive),
                maximumGapSeconds: maxGap, nonIncreasingTimestamps: nonIncreasing))
        })
    }

    public var status: String {
        let required = ["accelerometer", "gyroscope"]
        if !required.allSatisfy({ name in streams.contains { $0.name == name && $0.available } }) { return "unavailable" }
        let stages = Set(events.map(\.event))
        if capped || droppedSamples > 0 || interruptions > 0 || events.contains(where: { $0.event == "sensor_error" }) ||
            !Set(["anchor", "base", "top"]).isSubset(of: stages) ||
            !required.allSatisfy({ name in samples.contains { $0.stream == name } }) { return "partial" }
        return "captured"
    }

    /// Compact sidecar, atomic write and checksum; the existing manifest stays
    /// small and old height bundles without this optional attachment still read.
    func write(id: String, directory: URL) throws -> RawInertialAttachment {
        guard measurementId == id else { throw RawCaptureError.writeFailed("IMU measurement identity mismatch") }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Encode the small header normally, then append the three arrays in
        // batches. This keeps the exact v1 fields without holding the complete
        // JSON document (or a second copy for checksum verification) in RAM.
        struct Document: Encodable {
            let recording: RawInertialRecording
            let statistics: [String: StreamStatistics]
            let status: String
            enum Keys: String, CodingKey { case streamStatistics, status }
            func encode(to encoder: Encoder) throws {
                try recording.encode(to: encoder)
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(statistics,forKey: .streamStatistics)
                try c.encode(status,forKey: .status)
            }
        }
        let recordingStatus = status
        var header = self
        header.samples = []; header.events = []; header.observations = []
        let metadata = try encoder.encode(Document(recording: header, statistics: streamStatistics, status: recordingStatus))
        guard var fields = try JSONSerialization.jsonObject(with: metadata) as? [String: Any] else {
            throw RawCaptureError.writeFailed("Invalid IMU metadata")
        }
        for key in ["samples", "events", "observations"] { fields.removeValue(forKey: key) }
        let prefix = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])

        let manager = FileManager.default
        let staging = directory.appendingPathComponent(".imu-\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: staging.path, contents: nil) else {
            throw RawCaptureError.writeFailed("Could not stage IMU recording")
        }
        defer { try? manager.removeItem(at: staging) }
        let writer = try FileHandle(forWritingTo: staging)
        defer { try? writer.close() }
        var digest = SHA256(), count = 0
        func emit<D: DataProtocol>(_ bytes: D) throws {
            try writer.write(contentsOf: bytes)
            digest.update(data: bytes)
            count += bytes.count
        }
        func emitArray<Row: Encodable>(_ name: String, _ rows: [Row]) throws {
            try emit(Data(",\"\(name)\":[".utf8))
            for start in stride(from: 0, to: rows.count, by: 256) {
                let range = start..<min(start + 256, rows.count)
                let batch = try autoreleasepool { try encoder.encode(Array(rows[range])) }
                if start != 0 { try emit(Data([0x2c])) }
                try emit(batch.dropFirst().dropLast()) // The encoder's outer '[' and ']'.
            }
            try emit(Data([0x5d]))
        }
        try emit(prefix.dropLast()) // Final '}' comes after the streamed arrays.
        try emitArray("samples", samples)
        try emitArray("events", events)
        try emitArray("observations", observations)
        try emit(Data([0x7d]))
        try writer.synchronize()
        try writer.close()

        let wantedHash = digest.finalize()
        let file = RawCapturedFile(file: "imu.json", bytes: count,
                                  sha256: wantedHash.map { String(format: "%02x", $0) }.joined())
        let destination = try file.checkedURL(in: directory)
        let reader = try FileHandle(forReadingFrom: staging)
        defer { try? reader.close() }
        var actualHash = SHA256(), actualCount = 0
        while let chunk = try reader.read(upToCount: 64 * 1024), !chunk.isEmpty {
            actualHash.update(data: chunk); actualCount += chunk.count
        }
        guard actualCount == count, actualHash.finalize() == wantedHash else {
            throw RawCaptureError.writeFailed("IMU recording failed checksum validation")
        }
        try reader.close()
        // A raw bundle is claimed for one writer. Never overwrite an existing
        // sidecar, including a previous valid file in an interrupted bundle.
        try manager.moveItem(at: staging, to: destination)
        return .init(file: file, status: recordingStatus, sampleCount: samples.count, observationCount: observations.count)
    }
}

/// Bounded, thread-safe foreground evidence buffer. Two seconds of pre-roll
/// help estimate stationary bias; no disk or UI work runs in sensor callbacks.
public final class RawIMUBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let platform: String
    private let timeUnit: String
    private let sensorClock: String
    private let hostClock: String
    private let arTimeUnit: String
    private let maximumSamples: Int
    private let maximumDuration: Double
    private var streams: [RawIMUStream] = []
    private var samples: [RawIMUSample] = []
    private var sampleHostTimes: [Double] = []
    private var events: [RawIMUEvent] = []
    private var observations: [RawHeightObservation] = []
    private var id: String?
    private var startHostSeconds: Double?
    private var active = false
    private var finished = false
    private var capped = false
    private var dropped = 0
    private var interruptions = 0

    public init(platform: String, timeUnit: String, sensorClock: String, hostClock: String,
                arTimeUnit: String, maximumSamples: Int = 40_000, maximumDuration: Double = 120) {
        self.platform = platform; self.timeUnit = timeUnit; self.sensorClock = sensorClock
        self.hostClock = hostClock; self.arTimeUnit = arTimeUnit
        self.maximumSamples = maximumSamples; self.maximumDuration = maximumDuration
    }

    public func arm(streams: [RawIMUStream]) {
        lock.lock(); defer { lock.unlock() }
        self.streams = streams; samples.removeAll(keepingCapacity: true); sampleHostTimes.removeAll(keepingCapacity: true)
        events.removeAll(keepingCapacity: true); observations.removeAll(keepingCapacity: true)
        id = nil; startHostSeconds = nil; active = true; finished = false; capped = false; dropped = 0; interruptions = 0
    }
    public var needsFreshArm: Bool { lock.lock(); defer { lock.unlock() }; return streams.isEmpty || finished }
    public func resume(host: String) {
        lock.lock(); defer { lock.unlock() }
        guard !finished, !capped else { return }
        if !active, id != nil { addEvent(.init(event: "resume", hostTimestamp: host, arTimestamp: nil, cameraPose: nil, note: nil)) }
        active = true
    }
    public func pause(host: String, reason: String) {
        lock.lock(); defer { lock.unlock() }
        if active, !finished, id != nil {
            interruptions += 1
            addEvent(.init(event: "pause", hostTimestamp: host, arTimestamp: nil, cameraPose: nil, note: reason))
        }
        active = false
    }
    public func begin(id: String, hostSeconds: Double, event: RawIMUEvent) {
        lock.lock(); defer { lock.unlock() }
        let kept = zip(samples, sampleHostTimes).filter { $0.1 >= hostSeconds - 2 }
        samples = kept.map(\.0); sampleHostTimes = kept.map(\.1)
        self.id = id; startHostSeconds = hostSeconds; events = [event]; observations = []
        finished = false; capped = false; dropped = 0; interruptions = 0
    }
    public func mark(_ event: RawIMUEvent) {
        lock.lock(); defer { lock.unlock() }; guard id != nil, !finished else { return }; addEvent(event)
    }
    private func addEvent(_ event: RawIMUEvent) {
        if events.count < 128 { events.append(event) } else { capped = true }
    }
    public func observe(_ observation: RawHeightObservation) {
        lock.lock(); defer { lock.unlock() }
        guard id != nil, active, !finished, !capped else { return }
        guard observations.count < 700 else { capped = true; dropped += 1; return }
        observations.append(observation)
    }
    /// False requests the native listener to stop after the bounded capture.
    @discardableResult public func append(_ sample: RawIMUSample, hostSeconds: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active, !finished, !capped else { return false }
        guard let spec = streams.first(where: { $0.name == sample.stream }), spec.available,
              spec.columns.count == sample.values.count, sample.values.allSatisfy(\.isFinite),
              Double(sample.timestamp)?.isFinite == true, Double(sample.received)?.isFinite == true,
              hostSeconds.isFinite else { dropped += 1; return true }
        if let start = startHostSeconds {
            // A callback can capture its host time just before begin() takes
            // the lock, then arrive just after it. That is valid pre-roll,
            // not a backwards-clock failure or a reason to cap the recording.
            if hostSeconds < start - 2 { dropped += 1; return true }
            if samples.count >= maximumSamples || hostSeconds - start > maximumDuration {
                capped = true; dropped += 1; active = false; return false
            }
        } else if samples.count >= 2_000 {
            samples.removeFirst(1_000); sampleHostTimes.removeFirst(1_000)
        }
        samples.append(sample); sampleHostTimes.append(hostSeconds)
        return true
    }
    public func finish() -> RawInertialRecording? {
        lock.lock(); defer { lock.unlock() }; guard let id, !finished else { return nil }
        active = false; finished = true
        return .init(measurementId: id, platform: platform, sensorTimeUnit: timeUnit, hostTimeUnit: timeUnit,
            sensorClock: sensorClock, hostClock: hostClock, arTimeUnit: arTimeUnit, streams: streams,
            samples: samples, events: events, observations: observations, droppedSamples: dropped,
            capped: capped, interruptions: interruptions, maximumDurationSeconds: maximumDuration)
    }
}
