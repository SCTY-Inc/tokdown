import XCTest
@testable import TokDown

final class CaptureHealthTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func system(frames: Int64, heard: Bool = true, changed: Bool = false, error: String? = nil) -> SystemCaptureSnapshot {
        SystemCaptureSnapshot(frames: frames, heardAudio: heard, writeError: error, droppedBuffers: 0, outputDeviceChanged: changed)
    }

    private func mic(frames: Int64, heard: Bool = true, running: Bool = true, error: String? = nil) -> MicrophoneCaptureSnapshot {
        MicrophoneCaptureSnapshot(frames: frames, heardAudio: heard, writeError: error, isRunning: running)
    }

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    func testAdvancingFramesAreNotStalled() {
        var tracker = CaptureHealthTracker(startedAt: start)
        for second in 1...20 {
            let health = tracker.update(now: at(TimeInterval(second)), system: system(frames: Int64(second) * 48_000), microphone: mic(frames: Int64(second) * 48_000))
            XCTAssertEqual(health, CaptureHealth())
        }
    }

    func testFramesThatStopAdvancingForFiveSecondsAreStalled() {
        var tracker = CaptureHealthTracker(startedAt: start)
        _ = tracker.update(now: at(1), system: system(frames: 48_000), microphone: nil)
        XCTAssertFalse(tracker.update(now: at(5.9), system: system(frames: 48_000), microphone: nil).systemStalled)
        XCTAssertTrue(tracker.update(now: at(6), system: system(frames: 48_000), microphone: nil).systemStalled)
        XCTAssertFalse(tracker.update(now: at(7), system: system(frames: 96_000), microphone: nil).systemStalled)
    }

    func testCaptureThatNeverDeliversFramesIsStalled() {
        var tracker = CaptureHealthTracker(startedAt: start)
        XCTAssertTrue(tracker.update(now: at(5), system: system(frames: 0), microphone: nil).systemStalled)
    }

    func testSilentMicrophoneWarnsOnlyAfterGracePeriod() {
        var tracker = CaptureHealthTracker(startedAt: start)
        let grace = TimeInterval(MenuBarCoordinator.silenceGraceSeconds)
        XCTAssertFalse(tracker.update(now: at(grace - 1), system: nil, microphone: mic(frames: 1_000, heard: false)).microphoneSilent)
        XCTAssertTrue(tracker.update(now: at(grace), system: nil, microphone: mic(frames: 2_000, heard: false)).microphoneSilent)
    }

    func testMicrophoneFramesThatStopAdvancingForFiveSecondsAreStopped() {
        var tracker = CaptureHealthTracker(startedAt: start)
        _ = tracker.update(now: at(1), system: nil, microphone: mic(frames: 48_000))
        XCTAssertFalse(tracker.update(now: at(5.9), system: nil, microphone: mic(frames: 48_000)).microphoneStopped)
        XCTAssertTrue(tracker.update(now: at(6), system: nil, microphone: mic(frames: 48_000)).microphoneStopped)
        XCTAssertFalse(tracker.update(now: at(7), system: nil, microphone: mic(frames: 96_000)).microphoneStopped)
    }

    func testMicrophoneWriteErrorIsReportedWhenSystemHasNone() {
        var tracker = CaptureHealthTracker(startedAt: start)
        let health = tracker.update(now: at(1), system: system(frames: 1), microphone: mic(frames: 1, error: "disk full"))
        XCTAssertEqual(health.writeError, "disk full")
    }

    func testStoppedRecorderAndSystemSignalsAreReported() {
        var tracker = CaptureHealthTracker(startedAt: start)
        let health = tracker.update(
            now: at(10),
            system: system(frames: 1, heard: false, changed: true, error: "disk full"),
            microphone: mic(frames: 1, running: false)
        )
        XCTAssertTrue(health.microphoneStopped)
        XCTAssertTrue(health.systemSilent)
        XCTAssertTrue(health.outputChanged)
        XCTAssertEqual(health.writeError, "disk full")
    }

    func testDiskIsCheckedAtMostEveryThirtySeconds() {
        var tracker = CaptureHealthTracker(startedAt: start)
        XCTAssertTrue(tracker.shouldCheckDisk(now: at(1)))
        XCTAssertFalse(tracker.shouldCheckDisk(now: at(30)))
        XCTAssertTrue(tracker.shouldCheckDisk(now: at(31)))
    }

    func testLowDiskCarriesIntoHealth() {
        var tracker = CaptureHealthTracker(startedAt: start)
        tracker.recordDiskSpace(availableBytes: 999_999_999)
        XCTAssertTrue(tracker.update(now: at(1), system: nil, microphone: nil).lowDisk)
        tracker.recordDiskSpace(availableBytes: 1_000_000_000)
        XCTAssertFalse(tracker.update(now: at(2), system: nil, microphone: nil).lowDisk)
    }

    func testStartRefusedUnderTwoGigabytes() {
        XCTAssertEqual(
            DiskSpace.startRefusal(availableBytes: 1_500_000_000),
            "Not enough disk space to record: 1.5 GB free, 2 GB needed."
        )
        XCTAssertNil(DiskSpace.startRefusal(availableBytes: 2_000_000_000))
        XCTAssertNil(DiskSpace.startRefusal(availableBytes: nil))
        XCTAssertFalse(DiskSpace.isLowWhileRecording(availableBytes: nil))
    }
}
