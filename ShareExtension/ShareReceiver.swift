import Foundation
import UniformTypeIdentifiers
import UIKit

private enum ShareReceiveError: LocalizedError {
    case tooManyItems, tooLarge, unsupportedInput, missingContainer
    var errorDescription: String? {
        switch self {
        case .tooManyItems: return String(localized: "Select no more than 8 shared items.")
        case .tooLarge: return String(localized: "The shared content exceeds the 64 MiB limit.")
        case .unsupportedInput: return String(localized: "This item could not be shared with Luros.")
        case .missingContainer: return String(localized: "Luros shared storage is unavailable.")
        }
    }
}

private final class ReceiveState {
    private let lock = NSLock()
    private var storedError: Error?
    private var bytes: Int64 = 0
    func fail(_ error: Error) { lock.lock(); if storedError == nil { storedError = error }; lock.unlock() }
    func add(_ count: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard count <= ShareReceiver.maxItemBytes, bytes <= ShareReceiver.maxBatchBytes - count else {
            if storedError == nil { storedError = ShareReceiveError.tooLarge }
            return false
        }
        bytes += count
        return true
    }
    var error: Error? { lock.lock(); defer { lock.unlock() }; return storedError }
}

/// Stages provider data in a hidden directory, then atomically publishes one inbox batch.
final class ShareReceiver {
    fileprivate static let maxItemBytes: Int64 = 32 * 1024 * 1024
    fileprivate static let maxBatchBytes: Int64 = 64 * 1024 * 1024
    private static let maxItems = 8
    private static let timeout: TimeInterval = 60
    private let lock = NSLock()
    private var cancelled = false
    private var stagedDirectory: URL?
    private var progresses: [Progress] = []
    private var timeoutWork: DispatchWorkItem?

    func start(_ inputItems: [Any], completion: @escaping (Error?) -> Void) {
        guard let items = inputItems as? [NSExtensionItem] else { completion(ShareReceiveError.unsupportedInput); return }
        let providers = items.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty, providers.count <= Self.maxItems else {
            completion(providers.isEmpty ? ShareReceiveError.unsupportedInput : ShareReceiveError.tooManyItems); return
        }
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.fluoxetine.luros") else {
            completion(ShareReceiveError.missingContainer); return
        }
        let batchID = UUID()
        let root = container.appendingPathComponent("ShareInbox", isDirectory: true)
        let pending = root.appendingPathComponent(".pending-\(batchID.uuidString)", isDirectory: true)
        let published = root.appendingPathComponent(batchID.uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
            lock.lock(); stagedDirectory = pending; lock.unlock()
        } catch { completion(error); return }

        let state = ReceiveState()
        let group = DispatchGroup()
        let finishOnce = FinishOnce()
        let timeout = DispatchWorkItem { [weak self] in
            self?.cancel()
            finishOnce.run { completion(ShareReceiveError.unsupportedInput) }
        }
        lock.lock(); timeoutWork = timeout; lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.timeout, execute: timeout)

        for (index, provider) in providers.enumerated() {
            group.enter()
            let itemDirectory = pending.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do { try FileManager.default.createDirectory(at: itemDirectory, withIntermediateDirectories: false) }
            catch { state.fail(error); group.leave(); continue }

            let isURL = provider.hasItemConformingToTypeIdentifier(UTType.url.identifier)
            let textType = isURL ? UTType.url.identifier : UTType.plainText.identifier
            if provider.hasItemConformingToTypeIdentifier(textType), provider.canLoadObject(ofClass: NSString.self) {
                provider.loadItem(forTypeIdentifier: textType, options: nil) { [weak self] object, error in
                    defer { group.leave() }
                    guard let self, !self.isCancelled else { return }
                    if let error { state.fail(error); return }
                    let text: String?
                    if let value = object as? String { text = value }
                    else if let url = object as? URL { text = url.absoluteString }
                    else { text = nil }
                    guard let text, let data = text.data(using: .utf8) else { state.fail(ShareReceiveError.unsupportedInput); return }
                    self.write(data, name: isURL ? "Shared URL.txt" : "Shared Text.txt", to: itemDirectory, state: state)
                }
            } else {
                let type = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
                    .first(where: { $0.conforms(to: .item) || $0.conforms(to: .content) || $0.conforms(to: .image) || $0.conforms(to: .movie) || $0.conforms(to: .audio) })
                guard let type else { state.fail(ShareReceiveError.unsupportedInput); group.leave(); continue }
                let progress = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { [weak self] url, error in
                    defer { group.leave() }
                    guard let self, !self.isCancelled else { return }
                    if let error { state.fail(error); return }
                    guard let url else { state.fail(ShareReceiveError.unsupportedInput); return }
                    let name = provider.suggestedName ?? url.lastPathComponent
                    do {
                        let destination = itemDirectory.appendingPathComponent(Self.safeFilename(name, fallback: "Shared-\(index + 1)"))
                        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                        guard state.add(size) else { throw ShareReceiveError.tooLarge }
                        try FileManager.default.copyItem(at: url, to: destination)
                    } catch { state.fail(error) }
                }
                lock.lock(); progresses.append(progress); lock.unlock()
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let isCancelled = self.cancelled; let staging = self.stagedDirectory; self.lock.unlock()
            guard !isCancelled else { finishOnce.run { completion(ShareReceiveError.unsupportedInput) }; return }
            guard let error = state.error, let staging else {
                if let error = state.error { self.removeStaging(staging); finishOnce.run { completion(error) }; return }
                guard let staging else { finishOnce.run { completion(ShareReceiveError.unsupportedInput) }; return }
                do {
                    try FileManager.default.moveItem(at: staging, to: published)
                    self.lock.lock(); self.stagedDirectory = nil; self.lock.unlock()
                    timeout.cancel()
                    finishOnce.run { completion(nil) }
                } catch { self.removeStaging(staging); finishOnce.run { completion(error) } }
                return
            }
            self.removeStaging(staging)
            finishOnce.run { completion(error) }
        }
    }

    func cancel() {
        lock.lock(); cancelled = true; progresses.forEach { $0.cancel() }
        let staging = stagedDirectory; stagedDirectory = nil; lock.unlock()
        removeStaging(staging)
    }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    private func write(_ data: Data, name: String, to directory: URL, state: ReceiveState) {
        guard state.add(Int64(data.count)) else { return }
        do { try data.write(to: directory.appendingPathComponent(name), options: .atomic) }
        catch { state.fail(error) }
    }
    private func removeStaging(_ directory: URL?) { if let directory { try? FileManager.default.removeItem(at: directory) } }
    private static func safeFilename(_ input: String, fallback: String) -> String {
        let leaf = URL(fileURLWithPath: input).lastPathComponent
        let cleaned = leaf.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":" }
        let value = String(String.UnicodeScalarView(cleaned)).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == "." || value == ".." ? fallback : String(value.prefix(180))
    }
}

private final class FinishOnce {
    private let lock = NSLock(); private var finished = false
    func run(_ body: () -> Void) { lock.lock(); defer { lock.unlock() }; guard !finished else { return }; finished = true; body() }
}
