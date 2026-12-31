import SwiftUI
import AppKit

struct MenuBarContentView: View {
    @Environment(MenuBarCoordinator.self) private var coordinator

    var body: some View {
        Group {
            if coordinator.state == .recording {
                if let title = coordinator.activeTitle {
                    Text(title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Button(action: { Task { await coordinator.stopRecording() } }) {
                    Label("Stop Recording", systemImage: "stop.circle")
                }
                Button(action: { coordinator.toggleLiveCaptions() }) {
                    Label(
                        coordinator.liveCaptionsVisible ? "Hide Live Captions" : "Show Live Captions",
                        systemImage: "captions.bubble"
                    )
                }
                if let warning = coordinator.captureWarning {
                    Label {
                        Text(warning)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                    }
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
            } else if coordinator.state == .transcribing {
                Label {
                    Text("Transcribing...")
                } icon: {
                    Image(systemName: "text.badge.checkmark")
                }
                .foregroundStyle(.secondary)
            } else {
                if !coordinator.upcomingMeetings.isEmpty {
                    ForEach(coordinator.upcomingMeetings) { meeting in
                        Button(action: {
                            Task { await coordinator.startRecording(meeting: meeting) }
                        }) {
                            Label {
                                Text("\(meeting.title)  \(meeting.timeWindowLabel)")
                            } icon: {
                                Image(systemName: "calendar")
                            }
                        }
                        .disabled(coordinator.isStarting)
                    }

                    Divider()
                }

                Button(action: { Task { await coordinator.startRecording() } }) {
                    Label("Record", systemImage: "waveform")
                }
                .disabled(coordinator.isStarting)
            }

            if let msg = coordinator.statusMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(coordinator.statusMessageIsError ? Color.red : Color.secondary)
            }

            Divider()

            if coordinator.latestTranscriptURL != nil {
                Button(action: { coordinator.openLatestTranscript() }) {
                    Label("Open Latest Transcript", systemImage: "doc.text")
                }
            }

            Button(action: { coordinator.openRecordingsFolder() }) {
                Label("Open Folder", systemImage: "folder")
            }

            Button(action: {
                SettingsWindowManager.shared.show(coordinator: coordinator)
            }) {
                Label("Settings", systemImage: "gear")
            }

            Button(action: { NSApplication.shared.terminate(nil) }) {
                Label("Quit", systemImage: "xmark.circle")
            }
        }
        .task {
            guard coordinator.state == .idle else { return }
            await coordinator.loadMeetings()
        }
    }
}

struct SettingsWindowView: View {
    var coordinator: MenuBarCoordinator
    private var settingsStore: SettingsStore { coordinator.settingsStore }
    /// Edited as typed text and parsed on change, so a trailing comma is not stripped
    /// while the user is still typing the next term.
    @State private var vocabularyText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Label("Audio Capture", systemImage: "waveform")
                    .font(.headline)

                Picker("Audio Capture", selection: binding(for: \.audioSource)) {
                    ForEach(AudioSource.allCases) { source in
                        Text(source.title).tag(source)
                    }
                }
                .pickerStyle(.segmented)

                Text("Meeting Audio records both the people you hear through your Mac and your microphone. Microphone Only is for dictation or in-person conversations.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("Save Folder", systemImage: "folder")
                    .font(.headline)

                Text(settingsStore.saveFolderURL.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }

            Button("Choose Folder…") { chooseSaveFolder() }

            VStack(alignment: .leading, spacing: 8) {
                Label("Vocabulary", systemImage: "character.book.closed")
                    .font(.headline)

                TextField("Vocabulary", text: $vocabularyText, prompt: Text("Comma-separated"))
                    .labelsHidden()
                    .onChange(of: vocabularyText) { _, newValue in
                        settingsStore.settings.vocabulary = AppSettings.parseVocabulary(newValue)
                        settingsStore.save()
                    }

                Text("Names and terms to help recognition, e.g. Claude, GiveCare")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Label("Live Captions", systemImage: "captions.bubble")
                    .font(.headline)

                // Through the coordinator, so a recording in progress reacts immediately.
                Toggle("Show live captions while recording", isOn: Binding(
                    get: { settingsStore.settings.showLiveCaptions },
                    set: { coordinator.setLiveCaptionsVisible($0) }
                ))
                Toggle("Hide captions from screen sharing", isOn: Binding(
                    get: { settingsStore.settings.hideCaptionsFromScreenShare },
                    set: { coordinator.setCaptionsHiddenFromScreenShare($0) }
                ))

                Text("A quick on-screen preview. The saved transcript comes from a more accurate pass after you stop. Some screen-sharing apps may still capture the captions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("Upcoming meetings appear directly in the menu bar when calendar access is allowed.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            vocabularyText = settingsStore.settings.vocabulary.joined(separator: ", ")
        }
    }

    private func chooseSaveFolder() {
        let panel = NSOpenPanel()
        panel.title = "Select Save Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settingsStore.setSaveFolder(url)
        }
    }

    private func binding<Value>(for keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settingsStore.settings[keyPath: keyPath] },
            set: { newValue in
                settingsStore.settings[keyPath: keyPath] = newValue
                settingsStore.save()
            }
        )
    }
}
