import SwiftUI
import AVFoundation

struct ContentView: View {
    @ObservedObject var viewModel: SessionViewModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false
    @State private var textInput = ""
    @State private var hasRequestedPermissions = false
    @State private var showQuickActions = false

    var body: some View {
        layeredContent
            .sheet(item: messageDraftBinding) { draft in
                MessageComposeView(draft: draft) { viewModel.phoneActions.messageDraft = nil }
                    .ignoresSafeArea()
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(viewModel: viewModel, rayBanManager: viewModel.rayBanManager, modeManager: viewModel.modeManager)
                    .tint(.appAccent)
            }
            .alert("Pair with PC?", isPresented: pairingBinding) {
                Button("Pair") { viewModel.confirmPairing() }
                Button("Cancel", role: .cancel) { viewModel.pendingPairing = nil }
            } message: {
                Text(pairingMessage)
            }
            .onChange(of: viewModel.modeManager.activeMode.id) { _, _ in showQuickActionsTemporarily() }
            .onChange(of: viewModel.notice) { _, notice in hideNoticeLater(notice) }
            .onAppear {
                // Default: the iPhone may lock – the app keeps listening through the glasses (pocket mode)
                UIApplication.shared.isIdleTimerDisabled = viewModel.config.keepScreenOn
                if DemoMode.showSettings { showSettings = true }
            }
            .onChange(of: viewModel.config.keepScreenOn) { _, on in UIApplication.shared.isIdleTimerDisabled = on }
            .onChange(of: scenePhase) { _, phase in viewModel.scenePhaseChanged(phase) }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
            .task { await requestPermissionsAndConnect() }
    }

    // MARK: - Layout

    private var layeredContent: some View {
        mainColumn
            .background(Color(.systemBackground).ignoresSafeArea())
            .animation(.smooth, value: viewModel.transcript.count)
            .animation(.smooth, value: viewModel.state)
            .animation(.smooth, value: viewModel.errorMessage)
            .animation(.smooth, value: viewModel.pendingPermission)
    }

    private var mainColumn: some View {
        VStack(spacing: 0) {
            headerSection
            centerSection
            cardsSection
            if showQuickActions {
                quickActionBar.padding(.top, 8).transition(.opacity)
            }
            textInputBar.padding(.horizontal, 16).padding(.top, 8)
            bottomControls.padding(.top, 12).padding(.bottom, 8)
        }
    }

    private var headerSection: some View {
        VStack(spacing: 0) {
            statusLine.padding(.horizontal, 20).padding(.top, 8)
            if !viewModel.phoneActions.timers.isEmpty {
                TimersBar(timers: viewModel.phoneActions.timers) { viewModel.phoneActions.cancel($0) }
                    .padding(.top, 12)
            }
            if !viewModel.canTalk && !viewModel.config.isConfigured && !viewModel.config.hasDirectKey {
                pairingHint.padding(.horizontal, 16).padding(.top, 16)
            }
        }
    }

    /// State indicator, small camera preview and the conversation
    private var centerSection: some View {
        VStack(spacing: 0) {
            if viewModel.transcript.isEmpty {
                Spacer(minLength: 0)
                stateIndicator
                Spacer(minLength: 0)
            } else {
                stateIndicator.padding(.top, 16).padding(.bottom, 8)
                TranscriptView(messages: viewModel.transcript, fileRequest: viewModel.bridge.fileRequest)
                    .frame(maxHeight: .infinity)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            cameraLayer
                .padding(.trailing, 16)
                .padding(.top, 12)
                .allowsHitTesting(false)
        }
    }

    private var cardsSection: some View {
        VStack(spacing: 0) {
            promptCards
            bannerStack
        }
    }

    /// Follow-up questions: call/message/navigation and tool approvals
    private var promptCards: some View {
        VStack(spacing: 0) {
            if let confirmation = viewModel.phoneActions.confirmation {
                ActionConfirmationCard(confirmation: confirmation,
                                       onSelect: { viewModel.confirmAction($0) },
                                       onCancel: { viewModel.dismissAction() })
                    .padding(.horizontal, 16).padding(.top, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let request = viewModel.pendingPermission {
                PermissionCard(request: request) { allow in
                    Task { await viewModel.answerPermission(request, allow: allow) }
                }
                .padding(.horizontal, 16).padding(.top, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var bannerStack: some View {
        VStack(spacing: 0) {
            if let code = viewModel.codeToast {
                codeToastBanner(code).padding(.horizontal, 16).padding(.top, 8)
            }
            if let notice = viewModel.notice {
                noticeBanner(notice).padding(.horizontal, 16).padding(.top, 8)
            }
            if let error = viewModel.errorMessage {
                errorBanner(error).padding(.horizontal, 16).padding(.top, 8)
            }
        }
    }

    // MARK: - Bindings and flows

    private var messageDraftBinding: Binding<MessageDraft?> {
        Binding(get: { viewModel.phoneActions.messageDraft }, set: { viewModel.phoneActions.messageDraft = $0 })
    }

    private var pairingBinding: Binding<Bool> {
        Binding(get: { viewModel.pendingPairing != nil }, set: { if !$0 { viewModel.pendingPairing = nil } })
    }

    /// Mode menu: the picker shows the active mode and switches it
    private var modeBinding: Binding<String> {
        Binding(get: { viewModel.modeManager.activeMode.id }, set: { selectMode(id: $0) })
    }

    private func selectMode(id: String) {
        guard let mode = viewModel.modeManager.visibleModes.first(where: { $0.id == id }) else { return }
        haptic(.light)
        viewModel.modeManager.setActiveMode(mode)
    }

    private var pairingMessage: String {
        let host = viewModel.pendingPairing?.host ?? ""
        let port = viewModel.pendingPairing.map { String($0.port) } ?? ""
        return "RayBan Claude will connect to \(host):\(port). Only confirm if you just scanned the QR code in your own dashboard."
    }

    private func hideNoticeLater(_ notice: String?) {
        guard notice != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if viewModel.notice == notice { viewModel.notice = nil }
        }
    }

    private func requestPermissionsAndConnect() async {
        guard !hasRequestedPermissions, !DemoMode.isActive else { return }
        hasRequestedPermissions = true
        if await viewModel.speechManager.requestAuthorization() {
            await viewModel.connect()
        } else {
            viewModel.errorMessage = "Microphone/speech recognition not allowed – enable it in iOS Settings"
        }
        // Timers set later from the glasses need notifications – ask now, while the app is open
        await viewModel.phoneActions.requestNotificationPermissionIfNeeded()
    }

    // MARK: - Camera

    /// Small live preview in the top right corner (the glasses only show one while they stream)
    @ViewBuilder
    private var cameraLayer: some View {
        if DemoMode.isActive {
            CameraThumbnail { DemoSceneView() }
        } else if viewModel.activeFrameSource == .iPhone {
            CameraThumbnail { CameraPreviewView(session: viewModel.cameraManager.captureSession) }
        } else {
            RayBanLayer(rayBanManager: viewModel.rayBanManager)
        }
    }

    // MARK: - Status line

    private var statusLine: some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                statusDot(frameSourceColor)
                Text(frameSourceLabel)
                if viewModel.activeFrameSource == .rayBan {
                    BatteryBadge(rayBanManager: viewModel.rayBanManager)
                }
            }
            .accessibilityElement(children: .combine)

            HStack(spacing: 6) {
                statusDot(routeColor)
                Text(routeLabel)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(routeAccessibility)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity)
    }

    private func statusDot(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .accessibilityHidden(true)
    }

    private var pairingHint: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "qrcode.viewfinder")
                .font(.title)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 4) {
                Text("Pair with your PC")
                    .font(.headline)
                Text("Start Claude on the PC, open the dashboard (localhost:18790) and scan the QR code with the iPhone camera.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .card()
    }

    // MARK: - State indicator

    /// One large indicator: icon, state and one line of detail (what you are saying, or a hint)
    private var stateIndicator: some View {
        let isLarge = viewModel.transcript.isEmpty
        let diameter: CGFloat = isLarge ? 128 : 80
        return VStack(spacing: isLarge ? 20 : 10) {
            ZStack {
                Circle().fill(stateColor.opacity(0.12))
                Image(systemName: stateSymbol)
                    .font(isLarge ? Font.largeTitle : Font.title)
                    .imageScale(.large)
                    .foregroundStyle(stateColor)
                    .symbolEffect(.variableColor.iterative, isActive: stateIsAudible)
                    .symbolEffect(.pulse, isActive: viewModel.state == .thinking)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: diameter, height: diameter)
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(viewModel.state.rawValue)
                    .font(.system(isLarge ? Font.TextStyle.largeTitle : Font.TextStyle.title2, design: .rounded, weight: .bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                Text(stateDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                if let cameraNote, isLarge || viewModel.frameSourceStatus.isError {
                    Text(cameraNote)
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, isLarge ? 32 : 96)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var stateSymbol: String {
        switch viewModel.state {
        case .disconnected: return "wifi.slash"
        case .idle: return "mic"
        case .standby: return "ear"
        case .listening: return "waveform"
        case .thinking: return "ellipsis"
        case .speaking: return "speaker.wave.2.fill"
        }
    }

    private var stateColor: Color {
        viewModel.state == .disconnected ? .secondary : .appAccent
    }

    /// Listening and speaking animate the symbol
    private var stateIsAudible: Bool {
        viewModel.state == .listening || viewModel.state == .speaking
    }

    /// Live transcription while you speak, otherwise one short hint
    private var stateDetail: String {
        if !viewModel.currentTranscription.isEmpty { return viewModel.currentTranscription }
        switch viewModel.state {
        case .disconnected: return "Tap the mic to connect."
        case .idle: return "Tap the mic to talk."
        case .standby: return "Or tap the mic to talk."
        case .listening: return "Go ahead."
        case .thinking: return "Claude is working on it."
        case .speaking: return "Tap the mic to stop."
        }
    }

    /// What the glasses camera is doing, when that is not obvious
    private var cameraNote: String? {
        guard viewModel.activeFrameSource == .rayBan else {
            if case .error(let message) = viewModel.frameSourceStatus { return message }
            return nil
        }
        switch viewModel.frameSourceStatus {
        case .error(let message): return message
        case .standby: return viewModel.canTalk ? "The glasses camera is off. It takes a photo only when you ask." : nil
        case .connecting: return "Connecting to the glasses …"
        case .connected, .disconnected: return nil
        }
    }

    // MARK: - Quick actions

    private var quickActionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(viewModel.modeManager.activeMode.quickActions, id: \.self) { question in
                    Button {
                        haptic(.light)
                        Task { await viewModel.sendText(question) }
                    } label: {
                        Text(question)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func showQuickActionsTemporarily() {
        withAnimation(.smooth) { showQuickActions = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            withAnimation(.smooth) { showQuickActions = false }
        }
    }

    // MARK: - Banner

    private func codeToastBanner(_ code: DetectedCode) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "qrcode")
                .font(.title3)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(code.typeLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(code.value)
                    .font(.subheadline)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Button { viewModel.copyCodeToClipboard(code) } label: {
                Image(systemName: "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Copy code")
            Button { viewModel.sendCodeToChat(code) } label: {
                Image(systemName: "arrow.up")
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Send code to Claude")
        }
        .card(padding: 12)
    }

    private func noticeBanner(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
    }

    private func errorBanner(_ error: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            Text(error)
                .font(.footnote)
                .lineLimit(3)
            Spacer(minLength: 0)
            Button { viewModel.errorMessage = nil } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .card(padding: 12)
    }

    // MARK: - Input

    private var textInputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message", text: $textInput, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .onSubmit(sendTextInput)
            if !textInput.isEmpty {
                Button(action: sendTextInput) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .accessibilityLabel("Send")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .frame(minHeight: 44)
        .background(Color(.secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .animation(.snappy, value: textInput.isEmpty)
    }

    private func sendTextInput() {
        let text = textInput
        textInput = ""
        haptic(.light)
        Task { await viewModel.sendText(text) }
    }

    /// Main actions in one row: new conversation, camera, microphone, mode, settings
    private var bottomControls: some View {
        HStack(alignment: .center, spacing: 0) {
            Button {
                haptic(.medium)
                viewModel.resetConversation()
            } label: {
                controlLabel(icon: "square.and.pencil", title: "New")
            }
            .accessibilityLabel("Reset conversation")

            Button {
                haptic(.light)
                viewModel.activeFrameSource = viewModel.activeFrameSource == .iPhone ? .rayBan : .iPhone
            } label: {
                controlLabel(icon: viewModel.activeFrameSource.icon, title: viewModel.activeFrameSource.shortLabel)
            }
            .accessibilityLabel("Switch camera, currently \(viewModel.activeFrameSource.rawValue)")

            micButton

            modeMenu

            Button {
                haptic(.light)
                showSettings = true
            } label: {
                controlLabel(icon: "gearshape", title: "Settings")
            }
            .accessibilityLabel("Settings")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }

    private func controlLabel(icon: String, title: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.title3)
                .frame(height: 26)
                .contentTransition(.symbolEffect(.replace))
            Text(title)
                .font(.caption2)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    /// Expert mode and its quick questions
    private var modeMenu: some View {
        Menu {
            Picker("Mode", selection: modeBinding) {
                ForEach(viewModel.modeManager.visibleModes) { mode in
                    Label(mode.name, systemImage: mode.icon).tag(mode.id)
                }
            }
            Section("Quick questions") {
                ForEach(viewModel.modeManager.activeMode.quickActions, id: \.self) { question in
                    Button(question) {
                        haptic(.light)
                        Task { await viewModel.sendText(question) }
                    }
                }
            }
        } label: {
            controlLabel(icon: viewModel.modeManager.activeMode.icon, title: viewModel.modeManager.activeMode.name)
        }
        .accessibilityLabel("Mode \(viewModel.modeManager.activeMode.name)")
    }

    /// Microphone button: talk, stop the answer, or connect when offline
    private var micButton: some View {
        Button {
            haptic(viewModel.state == .speaking ? .rigid : .medium)
            if viewModel.state == .speaking {
                viewModel.interruptSpeaking()
            } else if viewModel.canTalk {
                viewModel.toggleListening()
            } else {
                Task { await viewModel.connect() }
            }
        } label: {
            ZStack {
                Circle().fill(micIsDimmed ? Color(.tertiarySystemFill) : Color.appAccent)
                if viewModel.isProcessing && viewModel.state == .thinking {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: micButtonIcon)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(micIsDimmed ? Color.secondary : Color.white)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 68, height: 68)
            .background {
                if viewModel.state == .listening { ListeningPulse(color: .appAccent) }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .accessibilityLabel(micAccessibilityLabel)
    }

    // MARK: - Helpers

    /// Without a connection the button is dimmed (tapping reconnects)
    private var micIsDimmed: Bool {
        switch viewModel.state {
        case .listening, .thinking, .speaking: return false
        default: return !viewModel.canTalk
        }
    }

    private var micButtonIcon: String {
        switch viewModel.state {
        case .listening: return "mic.fill"
        case .thinking: return "ellipsis"
        case .speaking: return "stop.fill"
        case .disconnected: return "wifi.slash"
        case .idle, .standby: return "mic"
        }
    }

    private var micAccessibilityLabel: String {
        switch viewModel.state {
        case .listening: return "Stop listening"
        case .speaking: return "Interrupt speech"
        case .disconnected: return "Connect"
        case .standby: return "Speak – or just say \"Hey Claude\""
        default: return "Speak"
        }
    }

    private var routeColor: Color {
        switch viewModel.route {
        case .pc: return .green
        case .direct: return .orange
        case .none: return .red
        }
    }

    private var routeLabel: String {
        switch viewModel.route {
        case .pc: return viewModel.viaTailscale ? "PC connected (away)" : "PC connected"
        case .direct: return "No PC, direct"
        case .none: return "PC not connected"
        }
    }

    private var routeAccessibility: String {
        switch viewModel.route {
        case .pc: return viewModel.viaTailscale ? "Connected to the PC via Tailscale while away" : "Connected to the PC"
        case .direct: return "No PC, connected directly to Claude"
        case .none: return "Not connected"
        }
    }

    private var frameSourceLabel: String {
        let isGlasses = viewModel.activeFrameSource == .rayBan
        let name = isGlasses ? "Glasses" : "iPhone camera"
        switch viewModel.frameSourceStatus {
        case .connected: return isGlasses ? "\(name) connected" : "\(name) on"
        case .standby: return "\(name) ready"
        case .connecting: return "\(name) connecting"
        case .error: return "\(name) error"
        case .disconnected: return isGlasses ? "\(name) not connected" : "\(name) off"
        }
    }

    private var frameSourceColor: Color {
        switch viewModel.frameSourceStatus {
        case .connected, .standby: return .green
        case .connecting: return .orange
        case .error: return .red
        case .disconnected: return Color(.systemGray3)
        }
    }

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

private extension FrameSourceStatus {
    var isError: Bool {
        if case .error = self { return true }
        return false
    }
}

// MARK: - Approval card (permission relay)

struct PermissionCard: View {
    let request: PermissionRequest
    let answer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Claude wants to run \(request.toolName)", systemImage: "lock.shield")
                .font(.headline)
            if !request.description.isEmpty {
                Text(request.description)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if !request.inputPreview.isEmpty {
                Text(request.inputPreview)
                    .font(.system(.footnote, design: .monospaced))
                    .lineLimit(4)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemFill),
                                in: RoundedRectangle(cornerRadius: AppMetrics.tileRadius, style: .continuous))
            }
            HStack(spacing: 12) {
                Button(role: .destructive) { answer(false) } label: {
                    Label("Deny", systemImage: "xmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button { answer(true) } label: {
                    Label("Allow", systemImage: "checkmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            Text("Or just say \"Yes\" or \"No\".")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .card()
    }
}

// MARK: - Microphone is listening

/// Soft ring that fades out while the microphone is open (stands still with "Reduce Motion")
struct ListeningPulse: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Circle()
            .stroke(color.opacity(0.4), lineWidth: 2)
            .frame(width: 68, height: 68)
            .scaleEffect(pulse ? 1.35 : 1.0)
            .opacity(pulse ? 0 : 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                pulse = false
                withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { pulse = true }
            }
    }
}

// MARK: - Camera preview

/// Small rounded frame for the live camera image
struct CameraThumbnail<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AppMetrics.tileRadius, style: .continuous)
        content()
            .frame(width: 66, height: 88)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color(.separator), lineWidth: 1))
            .accessibilityHidden(true)
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewContainerView {
        let view = PreviewContainerView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewContainerView, context: Context) {}

    final class PreviewContainerView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            // layerClass is set to AVCaptureVideoPreviewLayer above
            layer as! AVCaptureVideoPreviewLayer // swiftlint:disable:this force_cast
        }
    }
}

// MARK: - Glasses preview

/// Separate subview so that only it is redrawn on every video frame.
/// Shows nothing while the glasses camera is off (it only takes photos on demand).
struct RayBanLayer: View {
    @ObservedObject var rayBanManager: RayBanManager

    var body: some View {
        if rayBanManager.latestImage != nil {
            CameraThumbnail { RayBanVideoView(rayBanManager: rayBanManager) }
        }
    }
}

struct BatteryBadge: View {
    @ObservedObject var rayBanManager: RayBanManager

    var body: some View {
        if let battery = rayBanManager.batteryLevel {
            Text("\(battery) %")
                .monospacedDigit()
                .foregroundStyle(battery < 15 ? Color.red : Color.secondary)
                .accessibilityLabel("Glasses battery \(battery) percent")
        }
    }
}

struct RayBanVideoView: UIViewRepresentable {
    @ObservedObject var rayBanManager: RayBanManager

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.backgroundColor = .black
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        return view
    }

    /// Called on every new frame (this used to run on a display link,
    /// which created a task per screen frame).
    func updateUIView(_ uiView: UIImageView, context: Context) {
        uiView.image = rayBanManager.latestImage
    }
}

// MARK: - Running timers

struct TimersBar: View {
    let timers: [RunningTimer]
    let onCancel: (RunningTimer) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(timers) { timer in
                    Button { onCancel(timer) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: timer.isAlarm ? "alarm" : "timer")
                                .foregroundStyle(.tint)
                            Text(timer.label).lineLimit(1)
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                Text(Self.remaining(until: timer.fireDate, now: context.date, isAlarm: timer.isAlarm))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .font(.footnote)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(timer.isAlarm ? "Alarm" : "Timer") \(timer.label), tap to delete")
                }
            }
            .padding(.horizontal, 16)
        }
    }

    static func remaining(until date: Date, now: Date, isAlarm: Bool) -> String {
        if isAlarm {
            return date.formatted(date: .omitted, time: .shortened)
        }
        let seconds = max(0, Int(date.timeIntervalSince(now)))
        return seconds >= 3600
            ? String(format: "%d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

// MARK: - Confirmation before call, message, navigation

struct ActionConfirmationCard: View {
    let confirmation: ActionConfirmation
    let onSelect: (ActionConfirmation.Option) -> Void
    let onCancel: () -> Void

    private var icon: String {
        switch confirmation.kind {
        case .call: return "phone.fill"
        case .message: return "message.fill"
        case .navigate: return "map.fill"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(confirmation.title, systemImage: icon)
                .font(.headline)
            if case .message(let text) = confirmation.kind {
                Text("“\(text)”")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            ForEach(confirmation.options) { option in
                Button { onSelect(option) } label: {
                    Text(option.label).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            Button(role: .cancel, action: onCancel) {
                Text("Cancel").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            if confirmation.options.count == 1 {
                Text("Or just say \"Yes\" or \"No\".")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .controlSize(.large)
        .card()
    }
}
