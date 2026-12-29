import Foundation

public final class CaptureBuffer: @unchecked Sendable {
    public static let maxCapacity = 60 * 48_000
    public enum Event: Equatable, Sendable { case started(String), failed(String) }
    public enum Error: Swift.Error, Equatable, Sendable {
        case invalidID, invalidCapacity, notArmed, unmatchedID, empty, failed
    }
    private enum State { case idle, armed, capturing, failed }

    private let lock = NSLock()
    private var _onEvent: ((Event) -> Void)?
    private var state: State = .idle
    private var activeID: String?
    private var capacity = 0, count = 0, storageCapacity = 0
    private var expectedSampleTime: Int64?
    private var peak: Float = 0

    var snapshot: (frames: Int, peak: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (count, peak)
    }
    private var storage: UnsafeMutablePointer<UInt32>?

    public var onEvent: ((Event) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onEvent }
        set { lock.lock(); _onEvent = newValue; lock.unlock() }
    }

    public init() {}
    deinit { storage?.deallocate() }

    public func arm(id: String, capacity: Int) throws {
        guard !id.isEmpty else { throw Error.invalidID }
        guard capacity > 0, capacity <= Self.maxCapacity else { throw Error.invalidCapacity }
        lock.lock()
        let needAlloc = storageCapacity < capacity
        lock.unlock()
        let fresh = needAlloc ? UnsafeMutablePointer<UInt32>.allocate(capacity: capacity) : nil
        fresh?.initialize(repeating: 0, count: capacity)
        lock.lock()
        if let ptr = fresh {
            if storageCapacity < capacity { storage?.deallocate(); storage = ptr; storageCapacity = capacity }
            else { ptr.deallocate() }
        }
        (activeID, self.capacity, count, expectedSampleTime, state, peak) = (id, capacity, 0, nil, .armed, 0)
        lock.unlock()
    }

    public func push(_ input: UnsafePointer<Float>, frames: Int, sampleTime: Int64) {
        var event: Event?
        var callback: ((Event) -> Void)?
        lock.lock()
        if (state == .armed || state == .capturing), let id = activeID, let base = storage {
            let (newCount, cOv) = count.addingReportingOverflow(frames)
            let (nextTime, tOv) = sampleTime.addingReportingOverflow(Int64(frames))
            var ok = frames > 0 && sampleTime >= 0 && !cOv && !tOv && newCount <= capacity
            ok = ok && (expectedSampleTime == nil || expectedSampleTime == sampleTime)
            if ok {
                let dst = base.advanced(by: count)
                var blockPeak: Float = 0
                for i in 0..<frames {
                    let s = input[i]
                    if !s.isFinite { ok = false; break }
                    dst[i] = s.bitPattern.littleEndian
                    blockPeak = max(blockPeak, abs(s))
                }
                peak = max(peak, blockPeak)
            }
            if ok {
                count = newCount; expectedSampleTime = nextTime
                if state == .armed { state = .capturing; event = .started(id); callback = _onEvent }
            } else {
                state = .failed; count = 0; expectedSampleTime = nil; peak = 0
                event = .failed(id); callback = _onEvent
            }
        }
        lock.unlock()
        if let event { callback?(event) }
    }

    public func finish(id: String) throws -> Data {
        lock.lock()
        guard let currentID = activeID, state != .idle else { lock.unlock(); throw Error.notArmed }
        guard currentID == id else { lock.unlock(); throw Error.unmatchedID }
        let (prevState, sampleCount, ptr, cap) = (state, count, storage, storageCapacity)
        let detach = prevState == .capturing && sampleCount > 0 && ptr != nil
        if detach { storage = nil; storageCapacity = 0 }
        resetLocked()
        lock.unlock()
        if prevState == .failed { throw Error.failed }
        guard detach, let buffer = ptr else { throw Error.empty }
        let data = Data(bytes: buffer, count: sampleCount * MemoryLayout<UInt32>.stride)
        lock.lock()
        if storage == nil { storage = buffer; storageCapacity = cap } else { buffer.deallocate() }
        lock.unlock()
        return data
    }

    public func discard() { lock.lock(); resetLocked(); lock.unlock() }

    private func resetLocked() {
        (state, activeID, capacity, count, expectedSampleTime, peak) = (.idle, nil, 0, 0, nil, 0)
    }
}
