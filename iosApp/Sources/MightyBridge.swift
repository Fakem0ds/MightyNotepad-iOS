import Foundation
import UIKit
import AVFoundation
import PDFKit
import Vision
import LocalAuthentication
import UniformTypeIdentifiers

/// The phone side of the notepad: notes file, attachments, file pickers, OCR, PDF pages,
/// video stills and the smaller helpers the web page asks for.
/// The web page calls these through the bridge script (bridge.js) and gets a string back.
final class MightyBridge {
    weak var host: WebViewController?
    private let fm = FileManager.default
    private let worker = DispatchQueue(label: "com.mightynotepad.bridge", qos: .userInitiated)

    private var ocrState = "idle"
    private var ocrText = ""
    private var ocrCancel = false

    private var stillJobs: [String: String] = [:]
    private var stillSeq = 0

    private var videoPrepState = "idle"

    init(host: WebViewController) {
        self.host = host
    }

    // MARK: - Argument helpers

    private func str(_ args: [Any], _ i: Int) -> String {
        guard i < args.count, !(args[i] is NSNull) else { return "" }
        if let s = args[i] as? String { return s }
        if let n = args[i] as? NSNumber { return n.stringValue }
        return ""
    }

    private func int(_ args: [Any], _ i: Int) -> Int {
        guard i < args.count else { return 0 }
        if let n = args[i] as? NSNumber { return n.intValue }
        if let s = args[i] as? String { return Int(s) ?? 0 }
        return 0
    }

    private func bool(_ args: [Any], _ i: Int) -> Bool {
        guard i < args.count else { return false }
        if let n = args[i] as? NSNumber { return n.boolValue }
        if let s = args[i] as? String { return s == "true" || s == "1" }
        return false
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    private func decodeBase64(_ s: String) -> Data? {
        Data(base64Encoded: s, options: .ignoreUnknownCharacters)
    }

    // MARK: - Main dispatch

    func handle(_ fn: String, _ args: [Any]) -> String {
        switch fn {
        // Storage checks
        case "selfCheck":
            return "mighty-ok"
        case "checkSelfPermission":
            return "0"
        case "requestStoragePermission":
            return "asked"

        // Notes
        case "notesRead":
            return notesRead()
        case "notesWrite":
            return notesWrite(str(args, 0))

        // Attachments
        case "saveAttachment":
            return saveAttachment(str(args, 0), str(args, 1))
        case "readAttachment":
            return readAttachment(str(args, 0))
        case "readAttachmentChunk":
            return readAttachmentChunk(str(args, 0), int(args, 1), int(args, 2))
        case "attachmentHead":
            return attachmentHead(str(args, 0), int(args, 1))
        case "hasAttachment":
            return fm.fileExists(atPath: MightyPaths.attachmentURL(str(args, 0)).path) ? "1" : "0"
        case "attachmentSize":
            let url = MightyPaths.attachmentURL(str(args, 0))
            guard fm.fileExists(atPath: url.path) else { return "" }
            return String(fileSize(url))
        case "deleteAttachment":
            let key = str(args, 0)
            try? fm.removeItem(at: MightyPaths.attachmentURL(key))
            return "ok"
        case "attachmentSealed":
            return "0"
        case "sealAttachment":
            return ""
        case "unsealAttachment":
            return "not-sealed"

        // Folder, backups and export
        case "pickFolder":
            host?.presentFolderPicker()
            return "started"
        case "backupFolder":
            return folderName()
        case "clearFolder":
            UserDefaults.standard.removeObject(forKey: "mn.folderBookmark")
            UserDefaults.standard.removeObject(forKey: "mn.folderName")
            return "ok"
        case "saveBackup":
            return saveBackup(str(args, 0), str(args, 1))
        case "listBackups":
            return listBackups()
        case "readBackup":
            return readBackup(str(args, 0))
        case "writeFileToFolder":
            return writeFileToFolder(str(args, 0), str(args, 1), str(args, 2))
        case "exportAttachment":
            return exportAttachmentToFolder(str(args, 0), str(args, 1))
        case "exportAttachmentRaw":
            return exportAttachmentToFolder(str(args, 0), str(args, 1))
        case "saveFileOnce":
            return saveFileOnce(str(args, 0), str(args, 1), str(args, 2))
        case "exportAttachmentOnce":
            return exportAttachmentOnce(str(args, 0), str(args, 1))
        case "exportAttachmentRawOnce":
            return exportAttachmentOnce(str(args, 0), str(args, 1))
        case "pickBackupFile":
            host?.presentImportPicker(.backupFile)
            return "started"
        case "readPickedBackup":
            return readPickedBackup()
        case "pickedBackupIsZip":
            let name = (try? String(contentsOf: MightyPaths.pickedName, encoding: .utf8)) ?? ""
            let ext = (name as NSString).pathExtension.lowercased()
            return (ext == "zip" || ext == "mnbz") ? "1" : "0"

        // File picking for pages
        case "pickStoreFile":
            host?.presentImportPicker(.storeFile)
            return "started"
        case "pickStoreFileFor":
            host?.presentImportPicker(.storeFile, types: pickerTypes(for: str(args, 0)))
            return "started"
        case "storePickedFile":
            return storePickedFile(str(args, 0))

        // Sharing and messages
        case "shareText":
            let title = str(args, 0)
            let body = str(args, 1)
            let text = title.isEmpty ? body : (body.isEmpty ? title : title + "\n\n" + body)
            return (host?.presentShare(items: [text]) ?? false) ? "ok" : "err"
        case "shareConverted":
            return shareConverted(str(args, 0), str(args, 1))
        case "takeSharedText":
            return ""
        case "takeSharedFiles":
            return ""
        case "takeQuickNote":
            return ""
        case "shareTarget":
            return "{\"listed\":true,\"build\":\"iOS\"}"
        case "setSecureScreen":
            host?.secureScreen = bool(args, 0)
            return ""

        // File buttons inside the page (Add file, Attach image, cover)
        case "iosPickFrom":
            host?.presentAttachmentSource(for: str(args, 0))
            return "started"

        // Face ID / Touch ID
        case "bio.hasFingerprint":
            let ctx = LAContext()
            var err: NSError?
            return ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) ? "true" : "false"
        case "bio.authenticate":
            host?.authenticateBiometric()
            return ""
        case "bio.cancelUnlock":
            return ""
        case "bio.openSecuritySettings":
            if let url = URL(string: UIApplication.openSettingsURLString) {
                DispatchQueue.main.async {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
                return "true"
            }
            return "false"

        // Image text and codes
        case "imageLinks":
            return imageLinks(str(args, 0))
        case "startImageText":
            return startImageText(str(args, 0))
        case "imageTextState":
            return ocrState
        case "imageTextResult":
            return ocrState == "ok" ? ocrText : ""
        case "imageTextStop":
            ocrCancel = true
            ocrText = ""
            ocrState = "idle"
            return "ok"

        // PDF pages and document text
        case "pdfPageCount":
            return pdfPageCount(str(args, 0))
        case "renderPdfPage":
            return renderPdfPage(str(args, 0), int(args, 1), int(args, 2))
        case "documentText":
            return documentText(str(args, 0), str(args, 1))
        case "renderHtmlPages":
            return ""

        // Video and audio helpers
        case "videoInfo":
            return videoInfo(str(args, 0))
        case "gifStill":
            return gifStill(str(args, 0), int(args, 1), int(args, 2))
        case "videoStillStart":
            return videoStillStart(str(args, 0), int(args, 1))
        case "videoStillPoll":
            return videoStillResult(str(args, 0))
        case "videoStillGet":
            return videoStillResult(str(args, 0))
        case "startGifExtract":
            return "err|unsupported"
        case "gifExtractProgress":
            return "err|unsupported"
        case "gifFrameChunk":
            return ""
        case "cancelGifExtract":
            return ""
        case "videoPreviewUrl":
            return previewURL(str(args, 0))
        case "startVideoPreview":
            return startVideoPreview(str(args, 0))
        case "videoPreviewState":
            return videoPrepState
        case "videoPreviewStop":
            videoPrepState = "idle"
            return "ok"
        case "videoPreviewClear":
            return "ok"
        case "videoFullscreen":
            return "ok"
        case "lastPreviewInfo":
            return "native"
        case "decodeAudioToPcm":
            return decodeAudioToPcm(str(args, 0))

        // ZIP backups are not in this version yet. The page falls back to the
        // normal single-file backup code on its own.
        case "saveBackupZip", "startBackupZip", "startRestoreZipPicked", "startRestoreZipFromFolder":
            return "err|unsupported"
        case "backupZipState", "restoreZipState":
            return "err"
        case "restoreZipPicked", "restoreZipFromFolder":
            return ""
        case "takeRestoreZipNotes":
            return ""
        case "restoreZipError":
            return "ZIP backups are not ready in the iPhone version yet."
        case "cancelBackupZip", "cancelRestoreZip":
            return "ok"
        case "folderBackupKind":
            return ""

        default:
            return ""
        }
    }

    // MARK: - Notes

    private func notesRead() -> String {
        guard let data = try? Data(contentsOf: MightyPaths.notes), data.count <= 33_554_432 else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func notesWrite(_ text: String) -> String {
        guard let data = text.data(using: .utf8) else { return "err|empty" }
        do {
            try data.write(to: MightyPaths.notes, options: .atomic)
            return "ok|\(data.count)"
        } catch {
            return "err|write"
        }
    }

    // MARK: - Attachments

    private func saveAttachment(_ key: String, _ b64: String) -> String {
        guard !key.isEmpty, let data = decodeBase64(b64) else { return "err" }
        do {
            try data.write(to: MightyPaths.attachmentURL(key), options: .atomic)
            return "ok"
        } catch {
            return "err"
        }
    }

    private func readAttachment(_ key: String) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard let data = try? Data(contentsOf: url) else { return "" }
        return data.base64EncodedString()
    }

    private func readAttachmentChunk(_ key: String, _ offset: Int, _ count: Int) -> String {
        guard offset >= 0, count > 0, count <= 1_048_576 else { return "" }
        let url = MightyPaths.attachmentURL(key)
        guard let size = try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
              offset < size.intValue else { return "" }
        let length = min(count, size.intValue - offset)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        try? handle.seek(toOffset: UInt64(offset))
        guard let data = try? handle.read(upToCount: length), !data.isEmpty else { return "" }
        return data.base64EncodedString()
    }

    private func attachmentHead(_ key: String, _ count: Int) -> String {
        guard count > 0, count <= 4096 else { return "" }
        let url = MightyPaths.attachmentURL(key)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: count), !data.isEmpty else { return "" }
        return data.base64EncodedString()
    }

    // MARK: - Folder backups

    private func folderURL() -> URL? {
        guard let bookmark = UserDefaults.standard.data(forKey: "mn.folderBookmark") else { return nil }
        var stale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale
        ) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        return url
    }

    private func folderName() -> String {
        UserDefaults.standard.string(forKey: "mn.folderName") ?? ""
    }

    func storeFolder(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(bookmark, forKey: "mn.folderBookmark")
            UserDefaults.standard.set(url.lastPathComponent, forKey: "mn.folderName")
        }
    }

    private func uniqueName(_ raw: String, in folder: URL) -> String {
        let name = raw.isEmpty ? "file" : raw
        let ns = name as NSString
        let base = ns.deletingPathExtension
        let ext = ns.pathExtension
        var candidate = name
        var i = 2
        while fm.fileExists(atPath: folder.appendingPathComponent(candidate).path) && i <= 50 {
            candidate = ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            i += 1
        }
        return candidate
    }

    private func looksLikeBackupName(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        s = s.replacingOccurrences(of: "\\s*\\(\\d+\\)\\s*$", with: "", options: .regularExpression)
        if s.hasSuffix(".zip") { s = String(s.dropLast(4)) }
        s = s.replacingOccurrences(of: "\\s*\\(\\d+\\)\\s*$", with: "", options: .regularExpression)
        return s.hasSuffix(".mnb") || s.hasSuffix(".mnbz")
    }

    private func saveBackup(_ rawName: String, _ text: String) -> String {
        guard let folder = folderURL() else { return "no-folder" }
        let name = uniqueName(rawName.isEmpty ? "backup.mnb" : rawName, in: folder)
        do {
            try text.data(using: .utf8)?.write(to: folder.appendingPathComponent(name), options: .atomic)
            return "ok:\(name)"
        } catch {
            return "err"
        }
    }

    private func listBackups() -> String {
        guard let folder = folderURL() else { return "" }
        let files = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        let names = files.filter { looksLikeBackupName($0) }
        return names.joined(separator: "\n")
    }

    private func readBackup(_ name: String) -> String {
        guard !name.isEmpty, let folder = folderURL() else { return "" }
        let url = folder.appendingPathComponent((name as NSString).lastPathComponent)
        guard let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private func writeFileToFolder(_ rawName: String, _ mime: String, _ b64: String) -> String {
        guard let folder = folderURL() else { return "no-folder" }
        guard let data = decodeBase64(b64) else { return "err" }
        let name = uniqueName(rawName, in: folder)
        do {
            try data.write(to: folder.appendingPathComponent(name), options: .atomic)
            return "ok:\(name)"
        } catch {
            return "err"
        }
    }

    private func exportAttachmentToFolder(_ key: String, _ rawName: String) -> String {
        guard let folder = folderURL() else { return "no-folder" }
        let source = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: source.path) else { return "err" }
        let name = uniqueName(rawName, in: folder)
        do {
            try fm.copyItem(at: source, to: folder.appendingPathComponent(name))
            return "ok:\(name)"
        } catch {
            return "err"
        }
    }

    private func readPickedBackup() -> String {
        let url = MightyPaths.pickedFile
        guard let size = try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
              size.intValue <= 8_388_608,
              let data = try? Data(contentsOf: url) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Export picker helpers

    private func exportURL(name: String) -> URL {
        let dir = MightyPaths.exportDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var safe = name.isEmpty ? "file" : name
        safe = safe.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return dir.appendingPathComponent(safe)
    }

    private func saveFileOnce(_ name: String, _ mime: String, _ b64: String) -> String {
        guard let data = decodeBase64(b64) else { return "err" }
        let url = exportURL(name: name)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return "err"
        }
        host?.presentExportPicker(fileURL: url, name: url.lastPathComponent)
        return "started"
    }

    private func exportAttachmentOnce(_ key: String, _ name: String) -> String {
        let source = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: source.path) else { return "err" }
        let url = exportURL(name: name)
        do {
            try fm.copyItem(at: source, to: url)
        } catch {
            return "err"
        }
        host?.presentExportPicker(fileURL: url, name: url.lastPathComponent)
        return "started"
    }

    private func storePickedFile(_ key: String) -> String {
        let source = MightyPaths.pickedFile
        guard !key.isEmpty, fm.fileExists(atPath: source.path) else { return "err" }
        do {
            let dest = MightyPaths.attachmentURL(key)
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: source, to: dest)
            return "ok"
        } catch {
            return "err"
        }
    }

    private func pickerTypes(for mode: String) -> [UTType] {
        let m = mode.lowercased()
        if m.contains("image") { return [.image] }
        if m.contains("video") { return [.movie, .video] }
        if m.contains("audio") { return [.audio] }
        if m.contains("pdf") { return [.pdf] }
        if m.contains("text") { return [.plainText, .text] }
        return [.item]
    }

    // MARK: - Attachment URLs for the page

    private func attachmentURLString(_ key: String, mime: String? = nil) -> String {
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
        var url = LocalServer.shared.baseURL + "/att/" + encoded
        if let mime = mime, !mime.isEmpty {
            let m = mime.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
            url += "?m=" + m
        }
        return url
    }

    private func previewURL(_ key: String) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: url.path) else { return "" }
        return "ok|" + attachmentURLString(key, mime: "video/mp4")
    }

    private func startVideoPreview(_ key: String) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: url.path) else { return "err|missing" }
        videoPrepState = "busy|0"
        let link = attachmentURLString(key, mime: "video/mp4")
        DispatchQueue.main.async { [weak self] in
            self?.videoPrepState = "ok|" + link
        }
        return "started"
    }

    private func shareConverted(_ key: String, _ name: String) -> String {
        let source = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: source.path) else { return "err" }
        let url = exportURL(name: name)
        do {
            try fm.copyItem(at: source, to: url)
        } catch {
            return "err"
        }
        return (host?.presentShare(items: [url]) ?? false) ? "ok" : "err|library"
    }

    private func loadImage(_ key: String) -> UIImage? {
        let url = MightyPaths.attachmentURL(key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    // MARK: - Codes and text in pictures

    private func imageLinks(_ key: String) -> String {
        guard let image = loadImage(key), let cg = image.cgImage else { return "" }
        let request = VNDetectBarcodesRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        try? handler.perform([request])
        var out: [String] = []
        var seen = Set<String>()
        for obs in request.results ?? [] {
            if let payload = obs.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !payload.isEmpty, !seen.contains(payload) {
                seen.insert(payload)
                out.append(payload)
            }
        }
        return out.joined(separator: "\n")
    }

    private func recognizeText(_ cgImage: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            var lines: [String] = []
            for obs in request.results ?? [] {
                if let top = obs.topCandidates(1).first {
                    lines.append(top.string)
                }
            }
            return lines.joined(separator: "\n")
        } catch {
            return ""
        }
    }

    private func startImageText(_ key: String) -> String {
        guard let image = loadImage(key), let cg = image.cgImage else { return "" }
        ocrCancel = false
        ocrText = ""
        ocrState = "busy|0"
        worker.async { [weak self] in
            let text = self?.recognizeText(cg) ?? ""
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.ocrCancel { return }
                self.ocrText = text
                self.ocrState = "ok"
            }
        }
        return "started"
    }

    // MARK: - PDF

    private func pdfPageCount(_ key: String) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard let doc = PDFDocument(url: url) else { return "0" }
        return String(doc.pageCount)
    }

    private func renderPdfPage(_ key: String, _ index: Int, _ width: Int) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard let doc = PDFDocument(url: url), index >= 0, index < doc.pageCount,
              let page = doc.page(at: index) else { return "" }
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return "" }
        let w = min(max(width, 200), 1200)
        let scale = CGFloat(w) / bounds.width
        let size = CGSize(width: CGFloat(w), height: max(1, (bounds.height * scale).rounded()))
        let renderer = UIGraphicsImageRenderer(size: size)
        let img = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let cg = ctx.cgContext
            cg.saveGState()
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: scale, y: -scale)
            page.draw(with: .mediaBox, to: cg)
            cg.restoreGState()
        }
        guard let data = img.jpegData(compressionQuality: 0.82) else { return "" }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }

    private func documentText(_ key: String, _ name: String) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: url.path) else { return "" }
        var ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty { ext = url.pathExtension.lowercased() }
        if ext == "pdf" {
            return PDFDocument(url: url)?.string ?? ""
        }
        if ["png", "jpg", "jpeg", "webp", "gif", "bmp", "heic", "heif", "tif", "tiff"].contains(ext) {
            guard let image = UIImage(contentsOfFile: url.path), let cg = image.cgImage else { return "" }
            return recognizeText(cg)
        }
        if ["txt", "md", "markdown", "csv", "tsv", "json", "xml", "log", "html", "htm"].contains(ext) {
            guard let data = try? Data(contentsOf: url) else { return "" }
            var text = String(decoding: data, as: UTF8.self)
            if ext == "html" || ext == "htm" {
                text = text.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
                text = text.replacingOccurrences(of: "&nbsp;", with: " ")
                text = text.replacingOccurrences(of: "&amp;", with: "&")
                text = text.replacingOccurrences(of: "&lt;", with: "<")
                text = text.replacingOccurrences(of: "&gt;", with: ">")
            }
            return text
        }
        return ""
    }

    // MARK: - Video stills and audio

    private func videoInfo(_ key: String) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: url.path) else { return "" }
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { return "" }
        let size = track.naturalSize.applying(track.preferredTransform)
        let w = Int(abs(size.width).rounded())
        let h = Int(abs(size.height).rounded())
        guard w > 0, h > 0 else { return "" }
        let seconds = CMTimeGetSeconds(asset.duration)
        let ms = seconds.isFinite ? Int((seconds * 1000).rounded()) : 0
        return "ok|\(w)|\(h)|\(ms)"
    }

    private func stillJPEG(url: URL, atMs ms: Int, maxWidth: Int) -> String? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let clamp = CGFloat(min(max(maxWidth, 64), 1280))
        generator.maximumSize = CGSize(width: clamp, height: clamp * 4)
        let time = CMTime(value: CMTimeValue(max(0, ms)), timescale: 1000)
        guard let cg = try? generator.copyCGImage(at: time, actualTime: nil) else { return nil }
        let image = UIImage(cgImage: cg)
        guard let data = image.jpegData(compressionQuality: 0.82) else { return nil }
        return data.base64EncodedString()
    }

    private func gifStill(_ key: String, _ ms: Int, _ width: Int) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: url.path) else { return "" }
        guard let b64 = stillJPEG(url: url, atMs: max(0, ms), maxWidth: width > 0 ? width : 320) else {
            return "err|still"
        }
        return "ok|" + b64
    }

    private func videoStillStart(_ key: String, _ width: Int) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: url.path) else { return "" }
        stillSeq += 1
        let token = "s\(stillSeq)"
        stillJobs[token] = "wait"
        let maxW = width > 0 ? width : 320
        worker.async { [weak self] in
            let asset = AVURLAsset(url: url)
            let seconds = CMTimeGetSeconds(asset.duration)
            let ms: Int
            if seconds.isFinite && seconds > 2.0 {
                ms = 1000
            } else if seconds.isFinite && seconds > 0 {
                ms = Int((seconds * 500).rounded())
            } else {
                ms = 0
            }
            let b64 = self?.stillJPEG(url: url, atMs: ms, maxWidth: maxW)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.stillJobs[token] = b64.map { "ok|\($0)|\(ms)" } ?? "err|still"
            }
        }
        return token
    }

    private func videoStillResult(_ token: String) -> String {
        guard let value = stillJobs[token] else { return "err|token" }
        if value != "wait" {
            stillJobs.removeValue(forKey: token)
        }
        return value
    }

    private func decodeAudioToPcm(_ key: String) -> String {
        let url = MightyPaths.attachmentURL(key)
        guard fm.fileExists(atPath: url.path) else { return "" }
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .audio).first else { return "" }
        var sampleRate = 44100.0
        var channels = 2
        if let desc = track.formatDescriptions.first {
            let fmt = desc as! CMAudioFormatDescription
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee {
                if asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }
                if asbd.mChannelsPerFrame > 0 { channels = Int(asbd.mChannelsPerFrame) }
            }
        }
        guard let reader = try? AVAssetReader(asset: asset) else { return "" }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return "" }
        reader.add(output)
        guard reader.startReading() else { return "" }
        var data = Data()
        while let sample = output.copyNextSampleBuffer() {
            if let block = CMSampleBufferGetDataBuffer(sample) {
                var totalLength = 0
                var pointer: UnsafeMutablePointer<Int8>?
                let status = CMBlockBufferGetDataPointer(
                    block, atOffset: 0, lengthAtOffsetOut: nil,
                    totalLengthOut: &totalLength, dataPointerOut: &pointer
                )
                if status == kCMBlockBufferNoErr, let p = pointer, totalLength > 0 {
                    data.append(Data(bytes: p, count: totalLength))
                }
                if data.count > 400_000_000 { break }
            }
        }
        if data.isEmpty { return "" }
        let newKey = "pcm-" + UUID().uuidString
        do {
            try data.write(to: MightyPaths.attachmentURL(newKey), options: .atomic)
        } catch {
            return ""
        }
        let rate = Int(sampleRate.rounded())
        if channels < 1 { channels = 1 }
        return "ok|\(newKey)|\(rate)|\(channels)|\(data.count)"
    }
}
