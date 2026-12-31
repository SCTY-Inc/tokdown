import XCTest
@testable import TokDown

@MainActor
final class SettingsStoreTests: XCTestCase {
    private func makeSuite() -> UserDefaults {
        let suite = UserDefaults(suiteName: UUID().uuidString)!
        addTeardownBlock { suite.removePersistentDomain(forName: suite.description) }
        return suite
    }

    func testSaveAndLoadRoundTrips() {
        let suite = makeSuite()
        let store = SettingsStore(defaults: suite)

        store.settings.audioSource = .microphone
        store.settings.saveFolderPath = "/tmp/custom"
        store.save()

        let restored = SettingsStore(defaults: suite)
        XCTAssertEqual(restored.settings.audioSource, .microphone)
        XCTAssertEqual(restored.settings.saveFolderPath, "/tmp/custom")
    }

    func testMissingKeyReturnsDefaults() {
        let suite = makeSuite()
        let store = SettingsStore(defaults: suite)

        XCTAssertEqual(store.settings.audioSource, .systemAudio)
        XCTAssertTrue(store.settings.saveFolderPath.contains("Transcripts"))
    }

    func testCorruptDataReturnsDefaults() {
        let suite = makeSuite()
        suite.set(Data("not-json".utf8), forKey: "TokDown.Settings.V2")

        let store = SettingsStore(defaults: suite)
        XCTAssertEqual(store.settings.audioSource, .systemAudio)
        XCTAssertTrue(store.settings.saveFolderPath.contains("Transcripts"))
    }

    func testLegacyMicFallbackSettingIsIgnored() throws {
        let legacyJSON = #"{"saveFolderPath":"/tmp/custom","audioSource":"systemAudio","systemAudioMicFallback":false}"#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))

        XCTAssertEqual(settings.saveFolderPath, "/tmp/custom")
        XCTAssertEqual(settings.audioSource, .systemAudio)
    }

    func testSettingsSavedBeforeVocabularyDecodeWithEmptyVocabulary() throws {
        let oldJSON = #"{"saveFolderPath":"/tmp/custom","audioSource":"microphone"}"#
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(oldJSON.utf8))

        XCTAssertEqual(settings.audioSource, .microphone)
        XCTAssertEqual(settings.vocabulary, [])
        XCTAssertTrue(settings.showLiveCaptions)
        XCTAssertTrue(settings.hideCaptionsFromScreenShare)
    }

    func testLiveCaptionSettingsRoundTrip() {
        let suite = makeSuite()
        let store = SettingsStore(defaults: suite)
        store.settings.showLiveCaptions = false
        store.settings.hideCaptionsFromScreenShare = false
        store.save()

        let restored = SettingsStore(defaults: suite).settings
        XCTAssertFalse(restored.showLiveCaptions)
        XCTAssertFalse(restored.hideCaptionsFromScreenShare)
    }

    func testVocabularyRoundTrips() {
        let suite = makeSuite()
        let store = SettingsStore(defaults: suite)
        store.settings.vocabulary = ["Claude", "GiveCare"]
        store.save()

        XCTAssertEqual(SettingsStore(defaults: suite).settings.vocabulary, ["Claude", "GiveCare"])
    }

    func testParseVocabularyTrimsAndDropsEmptyTerms() {
        XCTAssertEqual(AppSettings.parseVocabulary(" Claude, GiveCare ,, ,Jane Doe,"), ["Claude", "GiveCare", "Jane Doe"])
        XCTAssertEqual(AppSettings.parseVocabulary(""), [])
    }
}
