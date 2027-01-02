import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 系统文档选择器的 SwiftUI 封装。
///
/// 为什么不用 SwiftUI 的 `.fileImporter`：
/// `.fileImporter` **不暴露 `asCopy` 参数**，永远返回原文件的安全域 URL。
/// 若 ZIP 位于 iCloud Drive 且尚未下载到本地，ZIPFoundation 的随机读取会直接失败，
/// 表现为「导入失败」或读不到任何数据库。
///
/// `asCopy: true` 让系统先把文件物化（必要时从 iCloud 下载）并复制进沙盒，
/// 再把沙盒内的 URL 交给回调，从根上消除这类失败。
struct DocumentPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    // Audio already materializes a coordinated copy, so use the original security-scoped URL.
    var asCopy = true
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(
            forOpeningContentTypes: contentTypes,
            asCopy: asCopy
        )
        controller.allowsMultipleSelection = false
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (URL) -> Void
        private let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard let url = urls.first else {
                onCancel()
                return
            }
            onPick(url)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

/// 把选择器返回的 URL 落到应用自管的临时目录，返回稳定可读的本地 URL。
///
/// 即使选择器已用 `asCopy: true` 复制过一遍，这里仍做一次协调读取 + 落盘：
/// - `NSFileCoordinator` 保证 iCloud 文件被驱逐或正在同步时不会读到半截数据；
/// - 落到自管目录后，来源 URL 被系统回收也不影响后续解析。
enum PickedFile {
    static func materialize(_ sourceURL: URL, shortName: Bool = false) throws -> URL {
        let access = sourceURL.startAccessingSecurityScopedResource()
        defer { if access { sourceURL.stopAccessingSecurityScopedResource() } }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SoundArchive-Picked", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let id = UUID().uuidString
        let destination = shortName
            ? directory.appendingPathComponent(id).appendingPathExtension(sourceURL.pathExtension)
            : directory.appendingPathComponent(id + "-" + sourceURL.lastPathComponent)

        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(
            readingItemAt: sourceURL,
            options: [],
            error: &coordinatorError
        ) { url in
            do {
                try FileManager.default.copyItem(at: url, to: destination)
            } catch {
                copyError = error
            }
        }

        if let error = copyError ?? coordinatorError {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return destination
    }
}
