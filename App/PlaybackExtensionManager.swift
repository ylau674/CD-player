import AppKit
import CDKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PlaybackExtensionManager: ObservableObject {
    @Published private(set) var extensions: [PlaybackExtensionRecord] = []
    @Published private(set) var isBusy = false
    @Published private(set) var restartIsRequired = false
    @Published var errorMessage: String?
    @Published private(set) var pendingDevelopmentPackage: URL?

    private let store: PlaybackExtensionStore
    var allowsAdHocDevelopmentExtensions: Bool { store.allowsAdHocDevelopmentExtensions }

    init(store: PlaybackExtensionStore) {
        self.store = store
    }

    func refresh() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func chooseAndInstall() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: PlaybackExtensionStore.packageExtension) ?? .package]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Install"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let packageURL = panel.url else { return }
            if allowsAdHocDevelopmentExtensions {
                pendingDevelopmentPackage = packageURL
            } else {
                install(from: packageURL)
            }
        }
    }

    func dismissDevelopmentApproval() {
        pendingDevelopmentPackage = nil
    }

    func approveDevelopmentInstall(from packageURL: URL) {
        pendingDevelopmentPackage = nil
        install(from: packageURL, approvingAdHocDevelopment: true)
    }

    func setEnabled(_ enabled: Bool, for record: PlaybackExtensionRecord) {
        perform {
            try await self.store.setEnabled(enabled, for: record.id)
        }
    }

    func remove(_ record: PlaybackExtensionRecord) {
        perform {
            try await self.store.remove(packageURL: record.packageURL)
        }
    }

    private func install(from packageURL: URL, approvingAdHocDevelopment: Bool = false) {
        perform {
            let hasSecurityScope = packageURL.startAccessingSecurityScopedResource()
            defer {
                if hasSecurityScope { packageURL.stopAccessingSecurityScopedResource() }
            }
            _ = try await self.store.install(
                from: packageURL, approvingAdHocDevelopment: approvingAdHocDevelopment
            )
        }
    }

    private func perform(_ operation: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await operation()
                try await reload()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func reload() async throws {
        extensions = try await store.installedExtensions()
        restartIsRequired = try await store.restartIsRequired()
    }
}

struct PlaybackExtensionsView: View {
    @ObservedObject var manager: PlaybackExtensionManager

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Optional playback extensions")
                    .font(.title2)
                Spacer()
                Button("Install…", action: manager.chooseAndInstall)
                    .disabled(manager.isBusy)
            }

            if manager.extensions.isEmpty {
                ContentUnavailableView(
                    "No Extensions Installed",
                    systemImage: "puzzlepiece.extension",
                    description: Text("Install a signed CD Player playback extension.")
                )
                .frame(maxWidth: .infinity, minHeight: 150)
            } else {
                List(manager.extensions) { record in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.displayName)
                                .font(.headline)
                            Text(record.version ?? record.id)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let error = record.error {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                        Spacer()
                        if record.error == nil {
                            Toggle("Enabled", isOn: Binding(
                                get: { record.isEnabled },
                                set: { manager.setEnabled($0, for: record) }
                            ))
                            .labelsHidden()
                            .help("Changes take effect after restarting CD Player.")
                            .disabled(manager.isBusy)
                        }
                        Button("Remove", role: .destructive) {
                            manager.remove(record)
                        }
                        .disabled(manager.isBusy)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
            }

            if manager.restartIsRequired {
                Label("Restart CD Player to apply extension changes.", systemImage: "arrow.clockwise")
                    .foregroundStyle(.secondary)
            }
            Text(manager.allowsAdHocDevelopmentExtensions
                ? "Development mode: locally signed extensions require approval. No publisher identity is verified for ad-hoc builds."
                : "Extensions must be signed by the same developer team as CD Player.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 360)
        .onAppear { Task { await manager.refresh() } }
        .confirmationDialog(
            "Trust this local development extension?",
            isPresented: Binding(
                get: { manager.pendingDevelopmentPackage != nil },
                set: { if !$0 { manager.dismissDevelopmentApproval() } }
            ),
            titleVisibility: .visible,
            presenting: manager.pendingDevelopmentPackage
        ) { packageURL in
            Button("Install and Trust This Build") {
                manager.approveDevelopmentInstall(from: packageURL)
            }
            Button("Cancel", role: .cancel) { manager.dismissDevelopmentApproval() }
        } message: { packageURL in
            Text("\(packageURL.lastPathComponent) will run native code with CD Player's permissions. Ad-hoc signing does not verify its publisher. Install only your own build or code you trust. Its signature will be pinned; a changed build must be removed and approved again.")
        }
        .alert("Extension Error", isPresented: Binding(
            get: { manager.errorMessage != nil },
            set: { if !$0 { manager.errorMessage = nil } }
        )) {
            Button("OK") { manager.errorMessage = nil }
        } message: {
            Text(manager.errorMessage ?? "The extension operation failed.")
        }
    }
}
