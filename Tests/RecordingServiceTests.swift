import XCTest
import AVFoundation
@testable import TokDown

final class RecordingServiceTests: XCTestCase {
    func testMicrophoneAccessGrantedMapsAuthorizedToTrue() {
        XCTAssertEqual(RecordingService.microphoneAccessGranted(for: .authorized), true)
    }

    func testMicrophoneAccessGrantedMapsDeniedToFalse() {
        XCTAssertEqual(RecordingService.microphoneAccessGranted(for: .denied), false)
    }

    func testMicrophoneAccessGrantedMapsRestrictedToFalse() {
        XCTAssertEqual(RecordingService.microphoneAccessGranted(for: .restricted), false)
    }

    func testMicrophoneAccessGrantedMapsNotDeterminedToNil() {
        XCTAssertNil(RecordingService.microphoneAccessGranted(for: .notDetermined))
    }

    func testRestartsOnlyWhenInterruptedAndUnderLimit() {
        XCTAssertFalse(RecordingService.shouldRestart(interrupted: false, restartsSoFar: 0))
        for restarts in 0..<RecordingService.maxRestarts {
            XCTAssertTrue(RecordingService.shouldRestart(interrupted: true, restartsSoFar: restarts))
        }
        XCTAssertEqual(RecordingService.maxRestarts, 3)
        XCTAssertFalse(RecordingService.shouldRestart(interrupted: true, restartsSoFar: RecordingService.maxRestarts))
    }

    func testMicrophoneFileKeepsUpToTwoChannelsAndMixesMoreToMono() {
        XCTAssertEqual(RecordingService.fileChannels(forInput: 1), 1)
        XCTAssertEqual(RecordingService.fileChannels(forInput: 2), 2)
        XCTAssertEqual(RecordingService.fileChannels(forInput: 4), 1)
    }
}
