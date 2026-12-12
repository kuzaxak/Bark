// Licensed under GPL-3.0. See LICENSE.
//
//  TabSnapshotStore.swift
//  NookWeb
//
//  Compressed disk-backed LRU cache of pre-detach viewport snapshots so waking
//  a discarded or unloaded tab paints its last frame immediately without a
//  white flash. Private tabs are never written to disk.
//

import Foundation
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

public actor TabSnapshotStore {
    public static let defaultMaxBytes = 150 * 1024 * 1024 // 150 MiB

    public let directory: URL
    public let maxBytes: Int

    public init(directory: URL, maxBytes: Int = TabSnapshotStore.defaultMaxBytes) {
        self.directory = directory
        self.maxBytes = max(1, maxBytes)
    }

    private func fileURL(for itemID: UUID) -> URL {
        directory.appendingPathComponent("\(itemID.uuidString).snap")
    }

    /// Compresses `pngData` off the main actor (HEIC when available, else JPEG)
    /// and writes it atomically to disk. Private tabs are ignored unconditionally.
    @discardableResult
    public func save(pngData: Data, for itemID: UUID, isPrivate: Bool) -> Bool {
        guard !isPrivate, !pngData.isEmpty else { return false }
        let encoded = Self.compress(pngData: pngData) ?? pngData
        guard !encoded.isEmpty else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = fileURL(for: itemID)
            try encoded.write(to: url, options: .atomic)
            enforceQuota()
            return true
        } catch {
            return false
        }
    }

    /// Reads the stored snapshot bytes for `itemID`, updating its mtime for LRU ordering.
    public func load(itemID: UUID) -> Data? {
        let url = fileURL(for: itemID)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    public func remove(itemID: UUID) {
        try? FileManager.default.removeItem(at: fileURL(for: itemID))
    }

    public func prune(keeping validIDs: Set<UUID>) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in entries where url.pathExtension == "snap" {
            let stem = url.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: stem), validIDs.contains(id) else {
                try? fm.removeItem(at: url)
                continue
            }
        }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func enforceQuota() {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        var files: [(url: URL, size: Int, modified: Date)] = []
        var total = 0
        for url in entries where url.pathExtension == "snap" {
            guard let values = try? url.resourceValues(forKeys: keys),
                  let size = values.fileSize else { continue }
            total += size
            files.append((url, size, values.contentModificationDate ?? .distantPast))
        }
        guard total > maxBytes else { return }
        files.sort { $0.modified < $1.modified }
        for file in files where total > maxBytes {
            try? fm.removeItem(at: file.url)
            total -= file.size
        }
    }

    private static func compress(pngData: Data) -> Data? {
        #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        guard let source = CGImageSourceCreateWithData(pngData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let out = NSMutableData()
        let preferredTypes: [CFString] = [UTType.heic.identifier as CFString, UTType.jpeg.identifier as CFString]
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.72]
        for type in preferredTypes {
            out.length = 0
            guard let dest = CGImageDestinationCreateWithData(out, type, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, image, options as CFDictionary)
            if CGImageDestinationFinalize(dest), out.length > 0 {
                return out as Data
            }
        }
        #endif
        return nil
    }
}
