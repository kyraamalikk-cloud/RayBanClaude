import SwiftUI
import UIKit

struct SettingsView: View {
    @ObservedObject var viewModel: SessionViewModel
    @ObservedObject var rayBanManager: RayBanManager
    @ObservedObject var modeManager: ModeManager
    @Environment(\.dismiss) private var dismiss

    @State private var portText = ""
    @State private var testResult: (ok: Bool, text: String)?
    @State private var isTesting = false
    @State private var showRayBanInstructions = false
    @State private var showAddCustomMode = false

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    connectionSection
                    if viewModel.config.connectionMode.usesPC {
                        pcSection
                    }
                    directSection
                    memorySection
                    modesSection
                }
                Group {
                    cameraSection
                    rayBanSection
                    triggerSection
                    gesturesSection
                    speechSection
                    handsFreeSection
                    voiceSection
                    aboutSection
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showRayBanInstructions) { RayBanInstructionsView() }
            .sheet(isPresented: $showAddCustomMode) { AddCustomModeView(modeManager: modeManager) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(viewModel.isConnected ? "Reconnect" : "Connect") {
                        Task { await viewModel.connect() }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
            .onAppear { portText = String(viewModel.config.gatewayPort) }
        }
    }

    // MARK: - Connection

    private var connectionSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: viewModel.isConnected ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(viewModel.isConnected ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(viewModel.isConnected ? "Connected" : "Not connected")
                        .font(.headline)
                    Text(connectionDetail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)

            Picker("Connection type", selection: $viewModel.config.connectionMode) {
                ForEach(ConnectionMode.allCases) { Text($0.label).tag($0) }
            }
        } header: {
            Text("Connection")
        } footer: {
            Text(connectionFooter)
        }
    }

    private var pcSection: some View {
        Section {
            LabeledContent("PC address") {
                TextField("192.168.178.20", text: $viewModel.config.gatewayHost)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }
            LabeledContent("Away (Tailscale)") {
                TextField("100.x.y.z, optional", text: $viewModel.config.remoteHost)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }
            LabeledContent("Port") {
                // Separate text state: the field used to jump straight back to 18790 when deleting
                TextField("18790", text: $portText)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.numberPad)
                    .onChange(of: portText) { _, text in
                        if let port = Int(text), (1024...65535).contains(port) { viewModel.config.gatewayPort = port }
                    }
            }
            LabeledContent("Token") {
                SecureField("from the dashboard", text: $viewModel.config.channelToken)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Button {
                testConnection()
            } label: {
                HStack {
                    Label("Test connection", systemImage: "bolt.horizontal.circle")
                    Spacer()
                    if isTesting {
                        ProgressView()
                    } else if let testResult {
                        Text(testResult.text)
                            .font(.footnote)
                            .foregroundStyle(testResult.ok ? Color.green : Color.red)
                    }
                }
            }
        } header: {
            Text("PC")
        } footer: {
            Text("Scanning the QR code fills these in. Add the Tailscale address to reach your PC when you are away.")
        }
    }

    private var connectionDetail: String {
        guard viewModel.isConnected else { return "Scan the QR code or enter the details" }
        return viewModel.viaTailscale ? "Away via Tailscale, on your Claude subscription" : "PC reachable, token valid"
    }

    private var connectionFooter: String {
        switch viewModel.config.connectionMode {
        case .channel:
            return "Run start.cmd on the PC and scan the QR code in the dashboard. Free with your Claude subscription."
        case .gateway:
            return "A gateway server on the PC with an Anthropic API key. You pay per request."
        case .direct:
            return "The iPhone asks Claude over the internet. Needs an API key, see below."
        }
    }

    // MARK: - No PC

    private var directSection: some View {
        Section {
            LabeledContent("API key") {
                SecureField("sk-ant-…", text: $viewModel.config.anthropicAPIKey)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if !viewModel.config.anthropicAPIKey.isEmpty && !viewModel.config.hasDirectKey {
                Label("This does not look like an Anthropic API key (it starts with sk-ant-)", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            Picker("Model", selection: $viewModel.config.directModel) {
                ForEach(DirectClaudeClient.models) { model in
                    VStack(alignment: .leading) {
                        Text(model.name)
                        Text(model.hint).font(.caption).foregroundStyle(.secondary)
                    }
                    .tag(model.id)
                }
            }
            if viewModel.config.connectionMode.usesPC {
                Toggle("Use when the PC is unreachable", isOn: $viewModel.config.directFallback)
            }
            Toggle("Web search", isOn: $viewModel.config.webSearchEnabled)
            if let url = URL(string: "https://console.anthropic.com/settings/keys") {
                Link(destination: url) { Label("Create an API key at Anthropic", systemImage: "key") }
            }
        } header: {
            Text("Without a PC")
        } footer: {
            Text("You pay per question (about 1–3 cents) and about 1 cent per web search. PC tools are not available. The key stays in this iPhone's Keychain.")
        }
    }

    // MARK: - Memory

    private var memorySection: some View {
        Section {
            NavigationLink {
                MemoryView(memory: viewModel.memory, enabled: $viewModel.config.memoryEnabled)
            } label: {
                LabeledContent {
                    Text(viewModel.config.memoryEnabled ? "\(viewModel.memory.items.count) entries" : "Off")
                } label: {
                    Label("What Claude knows about you", systemImage: "brain.head.profile")
                }
            }
        } header: {
            Text("Memory")
        } footer: {
            Text("Say \"Hey Claude, remember …\" and Claude keeps it, with or without the PC.")
        }
    }

    // MARK: - Modes

    private var modesSection: some View {
        Section {
            ForEach(VisionMode.builtInModes) { mode in
                Toggle(isOn: Binding(
                    get: { modeManager.isBuiltInModeVisible(mode.id) },
                    set: { _ in modeManager.toggleBuiltInModeVisibility(id: mode.id) }
                )) {
                    Label { Text(mode.name) } icon: { Image(systemName: mode.icon).foregroundStyle(mode.swiftColor) }
                }
                .disabled(mode.id == VisionMode.general.id)
            }
            ForEach(modeManager.customModes) { mode in
                Label { Text(mode.name) } icon: { Image(systemName: mode.icon).foregroundStyle(mode.swiftColor) }
            }
            .onDelete { indexSet in
                let modes = modeManager.customModes
                indexSet.map { modes[$0].id }.forEach { modeManager.deleteCustomMode(id: $0) }
            }
            Button {
                showAddCustomMode = true
            } label: {
                Label("Create custom mode", systemImage: "plus.circle")
            }
        } header: {
            Text("Expert modes")
        } footer: {
            Text("A mode gives Claude a field of expertise. Active: \(modeManager.activeMode.name). Swipe left to delete a custom mode.")
        }
    }

    // MARK: - Camera

    private var cameraSection: some View {
        Section {
            Picker("Camera", selection: $viewModel.activeFrameSource) {
                ForEach(FrameSourceType.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)

            LabeledContent("Status", value: viewModel.frameSourceStatus.label)

            VStack(alignment: .leading) {
                LabeledContent("Send an image every", value: String(format: "%.1f s", viewModel.config.videoFrameInterval))
                Slider(value: $viewModel.config.videoFrameInterval, in: 0.5...5.0, step: 0.5)
            }
            VStack(alignment: .leading) {
                LabeledContent("JPEG quality", value: "\(Int(viewModel.config.videoJPEGQuality * 100)) %")
                Slider(value: $viewModel.config.videoJPEGQuality, in: 0.3...1.0, step: 0.05)
            }
        } header: {
            Text("Camera")
        } footer: {
            Text("The current image goes to Claude with each question. Higher quality reads text better but uses more data.")
        }
    }

    // MARK: - Glasses

    private var rayBanSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "eyeglasses")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(rayBanManager.deviceModel ?? rayBanManager.glassesName)
                    if rayBanManager.deviceModel != nil {
                        Text(rayBanManager.glassesName).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let battery = rayBanManager.batteryLevel {
                    Label("\(battery) %", systemImage: batteryIcon(battery))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("Registration", value: rayBanManager.registrationLabel)
            LabeledContent("Microphone & voice", value: AudioSessionManager.shared.currentRouteLabel)
            if let open = rayBanManager.hingesOpen {
                LabeledContent("Temples", value: open ? "Open" : "Closed")
            }
            if let hint = rayBanManager.updateHint {
                Label(hint, systemImage: "arrow.down.circle").font(.footnote).foregroundStyle(.orange)
            }
            if rayBanManager.isRegistered {
                Button("Unregister glasses", role: .destructive) {
                    Task { await rayBanManager.unregister() }
                }
            } else {
                Button {
                    Task { await viewModel.connectGlasses() }
                } label: {
                    Label("Connect glasses via Meta AI", systemImage: "link.circle")
                }
            }
            Button {
                showRayBanInstructions = true
            } label: {
                Label("Ray-Ban Meta Gen 2 guide", systemImage: "book.closed")
            }
        } header: {
            Text("Ray-Ban Meta")
        } footer: {
            Text("Register once in the Meta AI app. After that the glasses' camera, microphone and speakers come first, the iPhone is the fallback.")
        }
    }

    /// v8.3: how Claude starts and what the glasses link does while idle
    private var triggerSection: some View {
        Section {
            Picker("Battery saver: connection when idle", selection: $viewModel.config.idleConnection) {
                ForEach(IdleConnection.allCases) { Text($0.label).tag($0) }
            }
            if viewModel.config.idleConnection == .offWhenIdle {
                Stepper("Switch off after \(viewModel.config.idleOffMinutes) min idle",
                        value: $viewModel.config.idleOffMinutes, in: 1...30)
            }
            LabeledContent("Connection now", value: rayBanManager.connectionSummary)
            Toggle("Tap = Claude (media key)", isOn: $viewModel.config.mediaTapTrigger)
            if viewModel.config.mediaTapTrigger {
                Toggle("Double tap = photo + question", isOn: $viewModel.config.mediaNextPhoto)
                Toggle("Ignore auto-play after put-on", isOn: $viewModel.config.ignoreAutoPlayAfterDon)
                LabeledContent("Tap trigger", value: MediaTapTrigger.shared.summary)
            }
            Toggle("Siri / Action Button trigger", isOn: $viewModel.config.siriTrigger)
            Toggle("Beep when listening", isOn: $viewModel.config.listenBeep)
        } header: {
            Text("Start Claude")
        } footer: {
            Text("\"Off until tap\" keeps no link to the glasses while idle – the best battery life. Tap the touchpad once: with no link open the tap is a play key, iOS gives it to this app and Claude listens. The link closes about 10 s after the answer. While music plays, the tap controls the music as usual; after music, say \"Hey Siri, ask Claude with RayBan Claude\" (or use the Action Button with the \"Ask Claude\" shortcut) and the tap is back after the answer. The wake word \"Hey Claude\" does not listen in this mode. Meta AI, photos and videos work as always.")
        }
    }

    private var gesturesSection: some View {
        Section {
            Toggle("Gestures (experimental)", isOn: $viewModel.config.glassesGestures)
            if viewModel.config.glassesGestures, rayBanManager.isRegistered {
                LabeledContent("Gestures", value: rayBanManager.gesturesActive ? "Active" : "Not active")
                if let hint = rayBanManager.gestureHint {
                    Label(hint, systemImage: "hand.tap").font(.footnote).foregroundStyle(.orange)
                }
                LabeledContent("Events received", value: "\(rayBanManager.gestureEventCount)")
                Toggle("Single tap = talk", isOn: $viewModel.config.glassesTapToTalk)
                Toggle("Glasses speech recognition (beta)", isOn: $viewModel.config.glassesSpeech)
                if viewModel.config.glassesSpeech {
                    Toggle("Test: Meta beeps only (listen while paused)", isOn: $viewModel.config.glassesPausedListen)
                }
                Toggle("Tap while Claude speaks = stop", isOn: $viewModel.config.tapStopsAnswer)
                Toggle("Stay awake while Claude thinks", isOn: $viewModel.config.thinkingKeepAlive)
                Toggle("Battery saver: free glasses audio when idle", isOn: $viewModel.config.releaseGlassesAudio)
                Toggle("Battery saver: close session when glasses are off", isOn: $viewModel.config.closeSessionWhenNotWorn)
                idleConnectionSettings
                Toggle("Use buttons (double-tap/capture)", isOn: $viewModel.config.glassesButtons)
                Toggle("Test: keep glasses camera on", isOn: $viewModel.config.glassesKeepCamera)
                Button("Reconnect gestures") { rayBanManager.reattachGestures(reason: "button", manual: true) }
                Button("Copy diagnostics (gesture log + SDK log)") {
                    let gestures = rayBanManager.gestureLog.reversed().joined(separator: "\n")
                    Task {
                        let sdk = await RayBanManager.sdkLogTail(maxLines: 80).joined(separator: "\n")
                        UIPasteboard.general.string = "== Gesture log (oldest first) ==\n\(gestures)\n\n== SDK log ==\n\(sdk)"
                        rayBanManager.logGesture("Diagnostics copied to clipboard")
                    }
                }
                DisclosureGroup("Gesture log (\(rayBanManager.gestureLog.count))") {
                    if rayBanManager.gestureLog.isEmpty {
                        Text("Nothing yet. Double-tap the touchpad or press the capture button.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(Array(rayBanManager.gestureLog.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
        } footer: {
            Text("Tap the touchpad once (or double-tap, or short-press the capture button) to talk. Double-press the capture button and Claude describes what you see. The log shows what the glasses send. No glasses gesture? Open raybanclaude://listen from the iPhone Action Button or a Shortcut.\n\nConnection when idle: \"Park\" pauses the glasses link about 10 s after an answer and a tap wakes it. \"Off when idle\" also switches it off after the set minutes; take the glasses off and put them on (or open the app) to arm it again. \"Always on\" keeps the link up and costs the glasses about 12 % battery per hour.")
        }
    }

    /// v8.2: what the glasses session does while nobody talks to Claude
    @ViewBuilder
    private var idleConnectionSettings: some View {
        // v8.3: the idle connection picker and "Connection now" moved up to "Start Claude"
        Toggle("Double tap = talk", isOn: $viewModel.config.glassesDoubleTap)
        Toggle("Restart silent glasses speech (watchdog)", isOn: $viewModel.config.speechWatchdog)
    }

    private func batteryIcon(_ level: Int) -> String {
        switch level {
        case ..<15: return "battery.0percent"
        case ..<40: return "battery.25percent"
        case ..<65: return "battery.50percent"
        case ..<90: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    // MARK: - Speech

    private var speechSection: some View {
        Section {
            Picker("Language", selection: $viewModel.config.speechLanguage) {
                ForEach(ClaudeConfig.supportedLanguages, id: \.code) { Text($0.name).tag($0.code) }
            }
            VStack(alignment: .leading) {
                LabeledContent("Send after a pause of", value: String(format: "%.1f s", viewModel.config.speechPauseThreshold))
                Slider(value: $viewModel.config.speechPauseThreshold, in: 0.5...3.0, step: 0.25)
            }
        } header: {
            Text("Speech")
        } footer: {
            Text("The language Claude listens and speaks in, and how long it waits before it sends your question.")
        }
    }

    private var handsFreeSection: some View {
        Section {
            Toggle("Wake word \"Hey Claude\"", isOn: $viewModel.config.wakeWordEnabled)
            Toggle("Keep listening after an answer", isOn: $viewModel.config.autoListen)
            Toggle("Instant answers (time, date, \"can you hear me\")", isOn: $viewModel.config.instantAnswers)
            Toggle("Listen when the iPhone is locked", isOn: $viewModel.config.listenWhenLocked)
            Toggle("Keep the display on", isOn: $viewModel.config.keepScreenOn)
        } header: {
            Text("Hands-free")
        } footer: {
            Text(viewModel.config.idleConnection == .offUntilTrigger && viewModel.activeFrameSource == .rayBan
                 ? "With \"Off until tap\" the wake word does not listen (an open microphone keeps the glasses in call mode). Tap the glasses or use Siri."
                 : viewModel.config.wakeWordEnabled
                 ? "Say \"Hey Claude\" or \"Claudi\", then your question. Recognition runs only on the iPhone. The orange microphone dot shows it is listening."
                 : "With the wake word off, tap the mic to talk.")
        }
    }

    private var voiceSection: some View {
        Section {
            if viewModel.config.connectionMode == .channel {
                LabeledContent("Voice", value: "Set on the PC")
            } else {
                LabeledContent("ElevenLabs key") {
                    SecureField("optional", text: $viewModel.config.elevenLabsAPIKey)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if !viewModel.config.elevenLabsAPIKey.isEmpty {
                    Picker("Voice", selection: $viewModel.config.elevenLabsVoiceId) {
                        ForEach(ElevenLabsVoice.allVoices) { Text("\($0.name) – \($0.description)").tag($0.id) }
                    }
                }
            }
        } header: {
            Text("Voice")
        } footer: {
            Text(viewModel.config.connectionMode == .channel
                 ? "The free iPhone voice is the default. Pick an ElevenLabs voice in the PC dashboard, or download a Premium voice in iOS Settings → Accessibility → Spoken Content."
                 : "Without an ElevenLabs key the free iPhone voice is used.")
        }
    }

    // MARK: - About

    private var aboutSection: some View {
        Section {
            LabeledContent("Version", value: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–") (build \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "–"))")
            if let url = URL(string: "https://github.com/MoinMornhart/RayBanClaude") {
                Link(destination: url) { Label("Project on GitHub", systemImage: "chevron.left.forwardslash.chevron.right") }
            }
        } header: {
            Text("About")
        } footer: {
            Text("Open source (MIT), fork of visionclaude. Not affiliated with Meta, Ray-Ban/EssilorLuxottica or Anthropic.")
        }
    }

    private func testConnection() {
        isTesting = true
        testResult = nil
        Task {
            do {
                try await viewModel.bridge.checkAuthorized()
                testResult = (true, "OK – token valid")
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                testResult = (false, error.localizedDescription)
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
            isTesting = false
        }
    }
}

// MARK: - Custom mode

struct AddCustomModeView: View {
    @ObservedObject var modeManager: ModeManager
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var selectedIcon = "star.fill"
    @State private var selectedColor = "#E87B35"
    @State private var systemPrompt = ""
    @State private var quickActionsText = ""

    private let iconOptions = [
        "star.fill", "heart.fill", "flame.fill", "leaf.fill", "hammer.fill", "paintbrush.fill", "wrench.fill", "scissors",
        "cart.fill", "bag.fill", "house.fill", "car.fill", "cross.case.fill", "stethoscope", "pill.fill", "book.fill",
        "graduationcap.fill", "music.note", "camera.fill", "fork.knife", "cup.and.saucer.fill", "pawprint.fill",
        "map.fill", "lightbulb.fill",
    ]
    private let colorOptions = [
        "#E87B35", "#EF4444", "#F59E0B", "#EAB308", "#22C55E", "#06B6D4",
        "#3B82F6", "#6366F1", "#A855F7", "#EC4899", "#F43F5E", "#84CC16",
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("e.g. Chef, Gardener, Tutor", text: $name)
                }
                Section("Icon") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 8) {
                        ForEach(iconOptions, id: \.self) { icon in
                            let isSelected = selectedIcon == icon
                            Button { selectedIcon = icon } label: {
                                Image(systemName: icon)
                                    .frame(width: 34, height: 34)
                                    .foregroundStyle(isSelected ? Color.white : Color.primary)
                                    .background(isSelected ? (Color(hex: selectedColor) ?? .orange) : Color(.tertiarySystemFill),
                                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(icon)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section("Colour") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 8) {
                        ForEach(colorOptions, id: \.self) { hex in
                            Button { selectedColor = hex } label: {
                                Circle()
                                    .fill(Color(hex: hex) ?? .orange)
                                    .frame(width: 34, height: 34)
                                    .overlay {
                                        if selectedColor == hex {
                                            Image(systemName: "checkmark")
                                                .font(.footnote.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(hex)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    TextEditor(text: $systemPrompt)
                        .frame(minHeight: 110)
                } header: {
                    Text("Instructions for Claude")
                } footer: {
                    Text("Describe the expertise and answer style, e.g. \"You are a chef. Identify ingredients and suggest quick dishes.\"")
                }
                Section {
                    TextField("What is this?, How do I cook this?", text: $quickActionsText)
                } header: {
                    Text("Quick questions")
                } footer: {
                    Text("Separate them with commas.")
                }
            }
            .navigationTitle("New mode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { save() }
                        .fontWeight(.semibold)
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                                  || systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func save() {
        let actions = quickActionsText.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        modeManager.addCustomMode(
            name: name.trimmingCharacters(in: .whitespaces),
            icon: selectedIcon,
            color: selectedColor,
            prompt: systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            quickActions: actions
        )
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
    }
}

// MARK: - Glasses guide

struct RayBanInstructionsView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Requirements") {
                    Text("Ray-Ban Meta (Gen 2 or Gen 1), Oakley Meta or Meta Ray-Ban Display")
                    Text("Meta AI app (version 290 or later) with the glasses paired there")
                    Text("Current glasses firmware (V128 or later). The Meta AI app prompts for updates.")
                    linkRow("Get the Meta AI app", "https://apps.apple.com/app/meta-ai/id1662457680")
                }
                Section {
                    StepRow(number: 1, text: "Meta AI app → Settings → your glasses → Developer mode → on")
                    StepRow(number: 2, text: "Restart the glasses: hold the button for 15 seconds, then press briefly")
                } header: {
                    Text("Turn on developer mode")
                } footer: {
                    Text("Developer mode can switch itself off after a firmware update. If so, turn it on again.")
                }
                Section("Connect in RayBan Claude") {
                    StepRow(number: 3, text: "Settings → \"Connect glasses via Meta AI\"")
                    StepRow(number: 4, text: "In the Meta AI app tap \"Allow\". You will land back here.")
                    StepRow(number: 5, text: "Tap the camera button on the main screen to switch to \"Glasses\" and confirm the camera permission")
                }
                Section("Tips for Gen 2") {
                    Text("Unfold the temples. The stream stops when they are closed and restarts when you open them.")
                    Text("One tap on the touchpad pauses the connection, another resumes it.")
                    Text("With gestures on (Settings → Ray-Ban Meta): double-tap the touchpad and Claude listens at once, no \"Hey Claude\" needed. A short press of the capture button takes a photo and Claude tells you what you see.")
                    Text("While gestures are on, tap-and-hold ends the connection (the app reconnects after a few seconds), and swiping on the temple may not change the volume. Adjust it on the iPhone or turn the gestures off.")
                    Text("Claude can take a sharp photo with the glasses on its own, e.g. to read text.")
                    Text("Below 10 % battery the glasses refuse the camera stream.")
                }
                Section("Problems?") {
                    Text("No glasses found: are they switched on, temples open, connected in the Meta AI app?")
                    Text("\"Device not available\": switch the glasses off and on, then connect again.")
                    linkRow("Meta Wearables docs", "https://wearables.developer.meta.com/docs/develop/")
                }
            }
            .navigationTitle("Set up Ray-Ban Meta")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.fontWeight(.semibold) }
            }
        }
    }

    @ViewBuilder
    private func linkRow(_ title: String, _ urlString: String) -> some View {
        if let url = URL(string: urlString) {
            Link(destination: url) { Label(title, systemImage: "arrow.up.right.square") }
        }
    }
}
