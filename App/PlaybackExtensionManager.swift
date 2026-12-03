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
    @Published private(set) var pendingReview: PlaybackExtensionInstallReview?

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
        // A dynamic type still matches by extension when the declared type is not registered.
        panel.allowedContentTypes = [UTType(filenameExtension: PlaybackExtensionStore.packageExtension) ?? .package]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.prompt = "Install"
        panel.begin { [weak self] response in
            guard let self, response == .OK, let packageURL = panel.url else { return }
            review(packageURL)
        }
    }

    /// Accepts one dropped package; returns false so the drop is refused otherwise.
    func installDropped(_ urls: [URL]) -> Bool {
        guard !isBusy, urls.count == 1, let packageURL = urls.first, packageURL.isFileURL,
              packageURL.pathExtension == PlaybackExtensionStore.packageExtension else { return false }
        review(packageURL)
        return true
    }

    func dismissReview() {
        pendingReview = nil
    }

    func confirm(_ review: PlaybackExtensionInstallReview) {
        pendingReview = nil
        perform {
            try await Self.withSecurityScope(review.sourceURL) {
                _ = try await self.store.install(review)
            }
        }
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

    private func review(_ packageURL: URL) {
        perform {
            try await Self.withSecurityScope(packageURL) {
                let review = try await self.store.review(from: packageURL)
                if review.requiresConfirmation {
                    self.pendingReview = review
                } else {
                    _ = try await self.store.install(review)
                }
            }
        }
    }

    private static func withSecurityScope(
        _ url: URL, _ operation: () async throws -> Void
    ) async throws {
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope { url.stopAccessingSecurityScopedResource() }
        }
        try await operation()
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
    @State private var isDropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Optional playback extensions")
                    .font(.title2)
                Spacer()
                Button("Install…", action: manager.chooseAndInstall)
                    .disabled(manager.isBusy)
                    .help("Choose a .cdplayerext package. Installing over an installed extension replaces it after confirmation.")
            }

            if manager.extensions.isEmpty {
                ContentUnavailableView(
                    "No Extensions Installed",
                    systemImage: "puzzlepiece.extension",
                    description: Text("Install a signed CD Player playback extension, or drop its .cdplayerext file here.")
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
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            manager.installDropped(urls)
        } isTargeted: { isDropTargeted = $0 }
        .onAppear { Task { await manager.refresh() } }
        .confirmationDialog(
            Self.title(for: manager.pendingReview),
            isPresented: Binding(
                get: { manager.pendingReview != nil },
                set: { if !$0 { manager.dismissReview() } }
            ),
            titleVisibility: .visible,
            presenting: manager.pendingReview
        ) { review in
            Button(Self.confirmation(for: review)) {
                manager.confirm(review)
            }
            Button("Cancel", role: .cancel) { manager.dismissReview() }
        } message: { review in
            Text(Self.message(for: review))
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

    private static func title(for review: PlaybackExtensionInstallReview?) -> String {
        guard let review else { return "" }
        if review.requiresDevelopmentApproval { return "Trust this local development extension?" }
        return "Replace \(review.manifest.displayName)?"
    }

    private static func confirmation(for review: PlaybackExtensionInstallReview) -> String {
        switch (review.requiresDevelopmentApproval, review.replacing != nil) {
        case (true, false): "Install and Trust This Build"
        case (true, true): "Replace and Trust This Build"
        case (false, _): "Replace"
        }
    }

    private static func message(for review: PlaybackExtensionInstallReview) -> String {
        let package = "\(review.manifest.displayName) \(review.manifest.version)"
        var parts: [String] = []
        if review.requiresDevelopmentApproval {
            parts.append("\(package) will run native code with CD Player's permissions. Ad-hoc signing does not verify its publisher. Install only your own build or code you trust. Its signature will be pinned; a changed build must be approved again.")
        }
        if let replacing = review.replacing {
            let installed = replacing.version.map { "the installed version \($0)" }
                ?? "the installed package, which could not be verified"
            let subject = review.requiresDevelopmentApproval ? "It" : package
            parts.append("\(subject) replaces \(installed). Restart CD Player to use the new version.")
        }
        return parts.joined(separator: " ")
    }
}
