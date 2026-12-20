import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(HealthKitService.self) private var healthKitService
    @AppStorage("weightUnit") private var weightUnit: WeightUnit = .kg
    @AppStorage("temperatureUnit") private var temperatureUnit: TemperatureUnit = .celsius
    @AppStorage("aiProvider") private var aiProvider: AIProvider = .appleOnDevice
    @AppStorage("aiModel") private var aiModelID = AIProviderCatalog.defaultModelID(for: .appleOnDevice)

    @State private var showingClearConfirmation = false
    @State private var sampleDataLoaded = false
    @State private var showingSampleConfirmation = false

    // Import/Export
    @State private var retryRemoval = false
    @State private var showingImporter = false
    @State private var pendingImportData: Data?
    @State private var showingImportOptions = false
    @State private var importExportMessage = ""
    @State private var showingImportResult = false

    // AI provider setup
    @State private var providerAPIKey = ""
    @State private var showingAPIKeyField = false
    @State private var providerHasKey = false
    @State private var consentGranted = false

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Form {
            Section {
                unitRow("Weight") {
                    PillSegmentedPicker(
                        options: WeightUnit.allCases,
                        selection: $weightUnit,
                        label: { $0.symbol }
                    )
                    .fixedSize()
                }

                unitRow("Temperature") {
                    PillSegmentedPicker(
                        options: TemperatureUnit.allCases,
                        selection: $temperatureUnit,
                        label: { $0.symbol }
                    )
                    .fixedSize()
                }
            } header: {
                sectionHeader("Units")
            }
            .listRowBackground(Notebook.paperRaised)

            Section {
                appleHealthSection
            } header: {
                sectionHeader("Apple Health")
            }
            .listRowBackground(Notebook.paperRaised)

            Section {
                aiProviderSection
                if aiProvider.isOnDevice {
                    onDeviceSection
                } else {
                    apiKeySection
                    modelPickerSection
                    consentSection
                }
            } header: {
                sectionHeader("AI")
            }
            .listRowBackground(Notebook.paperRaised)

            Section {
                Button {
                    exportData()
                } label: {
                    Label("Create Complete Backup", image: "ph.file-arrow-up")
                }

                Button {
                    showingImporter = true
                } label: {
                    Label("Import Aura Data", image: "ph.file-arrow-down")
                }

                #if DEBUG
                Button {
                    showingSampleConfirmation = true
                } label: {
                    Label(sampleDataLoaded ? "Sample Data Added" : "Load Sample Data",
                          image: sampleDataLoaded ? "ph.check" : "ph.download-simple")
                }
                .disabled(sampleDataLoaded)
                .confirmationDialog("Load sample data?", isPresented: $showingSampleConfirmation, titleVisibility: .visible) {
                    Button("Load Sample Data") {
                        SampleDataService.loadSampleData(into: modelContext)
                        sampleDataLoaded = true
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Adds example vitals, habits, lab results, medications, conditions, a diet plan and chat threads. Areas that already have your data are left as they are, so nothing is replaced.")
                }
                #endif

                Button(role: .destructive) {
                    showingClearConfirmation = true
                } label: {
                    Label("Clear All Data", image: "ph.trash")
                        .foregroundStyle(Notebook.signal)
                }
                .confirmationDialog("Clear all data?", isPresented: $showingClearConfirmation, titleVisibility: .visible) {
                    Button("Clear Everything", role: .destructive) {
                        clearAllData()
                    }
                } message: {
                    Text("This permanently deletes Aura's local health records, documents, conversations, API keys, and preferences. It does not delete data from Apple Health.")
                }
            } header: {
                sectionHeader("Data")
            }
            .listRowBackground(Notebook.paperRaised)

            Section {
                NavigationLink {
                    PrivacyView()
                } label: {
                    Label("Privacy", image: "ph.hand")
                }

                NavigationLink {
                    AcknowledgementsView()
                } label: {
                    Label("Acknowledgements", image: "ph.file-text")
                }

                Link(destination: URL(string: "mailto:hi@santiagoalonso.com?subject=Aura%20Health%20Support")!) {
                    Label("Contact Support", image: "ph.envelope")
                }
            } header: {
                sectionHeader("Privacy & Support")
            }
            .listRowBackground(Notebook.paperRaised)


            Section {
                HStack(alignment: .firstTextBaseline) {
                    Text("Version")
                    Spacer()
                    Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0")
                        .font(Notebook.mono(.body))
                        .foregroundStyle(Notebook.inkSecondary)
                }

                Link(destination: URL(string: "https://santiagoalonso.com")!) {
                    HStack {
                        Text("Made by").foregroundStyle(Notebook.inkSecondary)
                        Text("santiagoalonso.com")
                            .underline()
                            .foregroundStyle(Notebook.ink)
                    }
                }
            } header: {
                sectionHeader("About")
            }
            .listRowBackground(Notebook.paperRaised)
        }
        .foregroundStyle(Notebook.ink)
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .notebookBackground()
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.large)
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            importFile(result)
        }
        .confirmationDialog("Import Aura Data", isPresented: $showingImportOptions, titleVisibility: .visible) {
            Button("Merge with Existing Data") {
                performImport(mode: .merge)
            }
            Button("Replace Existing Data", role: .destructive) {
                performImport(mode: .replace)
            }
            Button("Cancel", role: .cancel) {
                pendingImportData = nil
            }
        } message: {
            Text("Merge adds records that are not already present. Replace switches to the backup only after the restore succeeds. Create a backup before replacing data.")
        }
        .alert("Aura Data", isPresented: $showingImportResult) {
            if retryRemoval {
                Button("Retry Cleanup") { Task { @MainActor in clearAllData(retryOnly: true) } }
            }
            Button("OK") { retryRemoval = false }
        } message: {
            Text(importExportMessage)
        }
        .onAppear {
            refreshAISetupState()
        }
        .onChange(of: aiProvider) {
            aiModelID = AIProviderCatalog.defaultModelID(for: aiProvider)
            providerAPIKey = ""
            showingAPIKeyField = false
            refreshAISetupState()
        }
    }

    // MARK: - Rows

    private func sectionHeader(_ title: String) -> some View {
        Text(title).kicker()
    }

    /// A unit label and its picker; the picker moves under the label at
    /// accessibility text sizes so neither is clipped.
    private func unitRow<Picker: View>(_ title: String, @ViewBuilder picker: () -> Picker) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        return layout {
            Text(title)
                .frame(maxWidth: .infinity, alignment: .leading)
            picker()
        }
    }

    // MARK: - Apple Health Section

    private var appleHealthSection: some View {
        Group {
            HStack {
                Label {
                    Text("Apple Health")
                        .font(.body)
                } icon: {
                    Image("ph.heartbeat")
                        .foregroundStyle(Notebook.ink)
                }

                Spacer()

                // One row: the status, or Connect when Apple Health is available but not yet asked
                if healthKitService.hasRequestedAccess {
                    StatusWord(text: "access requested", color: Notebook.ink)
                } else if healthKitService.isAvailable {
                    Button("Connect") {
                        Task { await healthKitService.requestAuthorization() }
                    }
                    .font(Notebook.mono(.subheadline, weight: .medium))
                    .foregroundStyle(Notebook.ink)
                    .buttonStyle(.borderless)
                } else {
                    StatusWord(text: "not available")
                }
            }

            if healthKitService.hasRequestedAccess {
                Button {
                    Task { await healthKitService.syncData(into: modelContext) }
                } label: {
                    if healthKitService.isSyncing {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            if let progress = healthKitService.syncProgress {
                                Text("Syncing \(progress.phase)... (\(progress.imported) imported)")
                                    .font(Notebook.mono(.caption))
                                    .foregroundStyle(Notebook.inkSecondary)
                            }
                        }
                    } else {
                        Label("Sync Now", image: "ph.arrows-clockwise")
                    }
                }
                .disabled(healthKitService.isSyncing)

                Button(role: .destructive) {
                    healthKitService.stopSyncing()
                } label: {
                    Label {
                        Text("Stop Syncing Apple Health")
                            .foregroundStyle(Notebook.signal)
                    } icon: {
                        Image("ph.x-circle")
                            .foregroundStyle(Notebook.signal)
                    }
                }

                if let lastSync = healthKitService.lastSyncDate {
                    Text("Last synced \(lastSync, format: .relative(presentation: .named))")
                        .font(Notebook.mono(.caption))
                        .foregroundStyle(Notebook.inkSecondary)
                }

                Text("Manage individual permissions in Settings → Health → Data Access & Devices.")
                    .font(.footnote)
                    .foregroundStyle(Notebook.inkSecondary)
            }

            if let error = healthKitService.error {
                InlineErrorBanner(message: error)
            }
        }
    }

    // MARK: - AI Provider

    private var aiProviderSection: some View {
        Picker(selection: $aiProvider) {
            ForEach(AIProvider.allCases) { provider in
                Text(provider.displayName).tag(provider)
            }
        } label: {
            Label("Provider", image: "ph.globe")
        }
    }

    /// The on-device model needs no key or consent; say whether it can run and why not.
    private var onDeviceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Apple on-device model")
                Spacer()
                StatusWord(text: OnDeviceAssistant.isAvailable ? "ready" : "not available",
                           color: OnDeviceAssistant.isAvailable ? Notebook.inRange : Notebook.inkSecondary)
            }
            Text(OnDeviceAssistant.unavailableReason
                 ?? "Runs on this iPhone and reads your Aura data through its tools. Nothing is sent anywhere. It reads text only; for PDF and photo lab reports, add your own Anthropic or OpenRouter key.")
                .font(.footnote)
                .foregroundStyle(Notebook.inkSecondary)
        }
    }

    private var apiKeySection: some View {
        Group {
            HStack {
                Label("\(aiProvider.displayName) API Key", image: "ph.key")
                Spacer()

                if providerHasKey {
                    StatusWord(text: "stored", color: Notebook.ink)
                    Button("Remove", role: .destructive) {
                        AIKeyStore.removeValue(for: aiProvider)
                        providerHasKey = false
                        consentGranted = false
                    }
                    .font(.caption)
                    .foregroundStyle(Notebook.signal)
                } else {
                    Button("Add Key") { showingAPIKeyField.toggle() }
                }
            }

            if showingAPIKeyField {
                HStack {
                    SecureField(aiProvider.keyPlaceholder, text: $providerAPIKey)
                        .textContentType(.password)
                    Button("Save") {
                        let trimmed = providerAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        if AIKeyStore.setValue(trimmed, for: aiProvider) {
                            providerAPIKey = ""
                            providerHasKey = true
                            showingAPIKeyField = false
                        }
                    }
                    .disabled(providerAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private var modelPickerSection: some View {
        HStack {
            Label {
                Text("Model")
                    .font(.body)
            } icon: {
                Image("ph.cpu")
                    .foregroundStyle(Notebook.ink)
            }

            Spacer()

            Picker("", selection: $aiModelID) {
                ForEach(AIProviderCatalog.models(for: aiProvider)) { model in
                    Text(model.displayName).tag(model.id)
                }
            }
            .labelsHidden()
            .fixedSize()
        }
    }

    private var consentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(
                get: { consentGranted },
                set: { value in
                    consentGranted = value
                    if value {
                        AIConsentStore().grant(for: aiProvider)
                    } else {
                        AIConsentStore().revoke(for: aiProvider)
                    }
                }
            )) {
                Text("Allow AI processing")
            }

            Text("When you explicitly send a message or attachment, Aura shares that content and health records returned by its read tools for that request with \(aiProvider.displayName). Nothing is sent automatically.")
                .font(.footnote)
                .foregroundStyle(Notebook.inkSecondary)

            Link(destination: aiProvider.privacyPolicyURL) {
                Text("Read \(aiProvider.displayName)'s privacy policy")
                    .font(.footnote)
                    .underline()
                    .foregroundStyle(Notebook.ink)
            }
        }
    }

    private func refreshAISetupState() {
        providerHasKey = AIKeyStore.value(for: aiProvider) != nil
        consentGranted = AIConsentStore().hasConsent(for: aiProvider)
        aiModelID = AIProviderCatalog.model(id: aiModelID, provider: aiProvider).id
    }

    // MARK: - Export

    private enum ShareError: LocalizedError {
        case unavailable
        var errorDescription: String? { "The share sheet could not open. Please try again." }
    }

    private func exportData() {
        do {
            let data = try ImportExportService.exportAllData(from: modelContext)
            guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
                var presenter = scene.keyWindow?.rootViewController else {
                throw ShareError.unavailable
            }
            while let next = presenter.presentedViewController { presenter = next }
            guard !presenter.isBeingDismissed, presenter.view.window != nil else {
                throw ShareError.unavailable
            }
            let backup = try TemporaryBackup(data: data)
            let sheet = UIActivityViewController(activityItems: [backup.fileURL], applicationActivities: nil)
            sheet.completionWithItemsHandler = { _, _, _, _ in backup.discard() }
            sheet.popoverPresentationController?.sourceView = presenter.view
            presenter.present(sheet, animated: true)
            guard sheet.presentingViewController != nil else {
                backup.discard()
                throw ShareError.unavailable
            }
        } catch {
            importExportMessage = "Export failed: \(error.localizedDescription)"
            showingImportResult = true
        }
    }

    // MARK: - Import

    private func importFile(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                pendingImportData = try Data(contentsOf: url)
                showingImportOptions = true
            } catch {
                importExportMessage = "Import failed: \(error.localizedDescription)"
                showingImportResult = true
            }
        case .failure(let error):
            importExportMessage = "Failed to select file: \(error.localizedDescription)"
            showingImportResult = true
        }
    }

    private func performImport(mode: ImportExportService.ImportMode) {
        guard let data = pendingImportData else { return }
        defer { pendingImportData = nil }

        do {
            let result = try ImportExportService.importData(data, into: modelContext, mode: mode)
            importExportMessage = result.summary
        } catch {
            importExportMessage = "Import failed: \(error.localizedDescription)"
        }
        showingImportResult = true
    }

    private func clearAllData(retryOnly: Bool = false) {
        retryRemoval = false
        do {
            if retryOnly {
                try DataLifecycleService.finishCleanup()
            } else {
                try DataLifecycleService.clearAllUserData(from: modelContext)
            }
            sampleDataLoaded = false
            importExportMessage = "All local Aura data and credentials were deleted."
        } catch let error as IncompleteRemoval {
            retryRemoval = true
            importExportMessage = error.localizedDescription
        } catch {
            importExportMessage = "Aura could not delete all data: \(error.localizedDescription)"
        }
        showingImportResult = true
    }
}
