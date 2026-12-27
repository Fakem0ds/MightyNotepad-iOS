import UIKit
import WebKit
import UniformTypeIdentifiers
import LocalAuthentication
import PhotosUI

enum PendingImport: Equatable {
    case none
    case storeFile
    case backupFile
    case folderPick
    case mediaInput(String)
}

/// Hosts the Mighty Notepad web app and connects it to the phone (the same job
/// MainActivity does on Android).
final class WebViewController: UIViewController, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler, UIDocumentPickerDelegate, PHPickerViewControllerDelegate {

    private var webView: WKWebView!
    private var bridge: MightyBridge!
    private var blurView: UIVisualEffectView?
    private var pendingImport: PendingImport = .none
    private var pendingExportName: String = ""
    private var pendingMediaKind: String = ""
    private var fallbackLabel: UILabel?
    private var statusBarLight = true

    var secureScreen = false

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return statusBarLight ? .lightContent : .darkContent
    }

    /// Padding that keeps the page clear of the notch, the clock and the home bar.
    /// The Android app draws the page below the status bar; on iPhone the page covers the
    /// whole screen, so the same space is added inside the page.
    private static let safeAreaScript = """
    (function () {
      function add() {
        try {
          if (document.getElementById('mn-ios-safe-area')) return;
          var st = document.createElement('style');
          st.id = 'mn-ios-safe-area';
          st.textContent = [
            '.topbar{padding-top:calc(var(--s-3) + env(safe-area-inset-top, 0px)) !important;}',
            '.menu{padding-top:calc(var(--s-4) + env(safe-area-inset-top, 0px)) !important;',
            'padding-bottom:calc(var(--s-4) + env(safe-area-inset-bottom, 0px)) !important;',
            'padding-left:calc(var(--s-4) + env(safe-area-inset-left, 0px)) !important;}',
            '.toast{bottom:calc(24px + env(safe-area-inset-bottom, 0px)) !important;}',
            '.dialog-backdrop{padding-top:calc(var(--s-4) + env(safe-area-inset-top, 0px)) !important;',
            'padding-bottom:calc(var(--s-4) + env(safe-area-inset-bottom, 0px)) !important;}',
            '.preview-overlay{padding-top:calc(var(--s-4) + env(safe-area-inset-top, 0px)) !important;',
            'padding-bottom:calc(var(--s-4) + env(safe-area-inset-bottom, 0px)) !important;',
            'padding-left:calc(var(--s-4) + env(safe-area-inset-left, 0px)) !important;',
            'padding-right:calc(var(--s-4) + env(safe-area-inset-right, 0px)) !important;}',
            '.preview-overlay.is-fullscreen{padding:0 !important;}',
            '.preview-overlay.is-fullscreen .preview-head{padding-top:calc(8px + env(safe-area-inset-top, 0px)) !important;',
            'padding-left:calc(10px + env(safe-area-inset-left, 0px)) !important;',
            'padding-right:calc(10px + env(safe-area-inset-right, 0px)) !important;}',
            '.preview-overlay.is-fullscreen .preview-controls{padding-bottom:calc(12px + env(safe-area-inset-bottom, 0px)) !important;}'
          ].join('');
          (document.head || document.documentElement).appendChild(st);
        } catch (e) {}
      }
      add();
      if (!document.getElementById('mn-ios-safe-area')) {
        document.addEventListener('DOMContentLoaded', add);
      }
    })();
    """

    /// Tells the phone when the page theme changes, so the clock and battery icons stay readable.
    private static let themeWatchScript = """
    (function () {
      function report() {
        try {
          window.webkit.messageHandlers.mighty.postMessage({ type: 'theme' });
        } catch (e) {}
      }
      function start() {
        try {
          var d = document.documentElement;
          if (!d) return;
          new MutationObserver(report).observe(d, {
            attributes: true,
            attributeFilter: ['data-mode', 'data-theme', 'data-look']
          });
          report();
        } catch (e) {}
      }
      if (document.documentElement) start();
      else document.addEventListener('DOMContentLoaded', start);
    })();
    """

    /// The page's Add file / Attach image / cover buttons are plain browser file inputs.
    /// On Android the app opens the phone picker for them. Here they are sent to the phone
    /// picker too, so the browser camera menu never shows and picked files reach the page.
    private static let inputPickScript = """
    (function () {
      function open(kind) {
        try { window.prompt('MNB:' + JSON.stringify(['iosPickFrom', kind])); } catch (e) {}
      }
      function kindFor(el) {
        if (!el || !el.closest) return '';
        if (el.id === 'noteFileInput') return 'noteFileInput';
        if (el.id === 'noteImageInput') return 'noteImageInput';
        if (el.id === 'coverInput') return 'coverInput';
        var label = el.closest('label.add-entry-btn, label.attach-label');
        if (label) {
          var f = label.getAttribute('for');
          if (f === 'noteFileInput') return 'noteFileInput';
          if (f === 'noteImageInput') return 'noteImageInput';
        }
        return '';
      }
      document.addEventListener('click', function (e) {
        var kind = kindFor(e.target);
        if (!kind) return;
        e.preventDefault();
        e.stopPropagation();
        if (e.stopImmediatePropagation) e.stopImmediatePropagation();
        open(kind);
      }, true);
      window.__mnFillInput = function (id, name, key, mime) {
        try {
          if (!id || !key) return;
          fetch('/att/' + encodeURIComponent(key)).then(function (r) { return r.blob(); }).then(function (b) {
            var f = new File([b], name || 'file', { type: mime || b.type || 'application/octet-stream' });
            var dt = new DataTransfer();
            dt.items.add(f);
            var inp = document.getElementById(id);
            if (!inp) return;
            inp.files = dt.files;
            inp.dispatchEvent(new Event('change', { bubbles: true }));
          }).catch(function () {});
        } catch (e) {}
      };
    })();
    """

    private static let themeLumaScript = "(function(){try{var el=document.querySelector('.topbar')||document.body;if(!el)return '';var c=getComputedStyle(el).backgroundColor||'';var m=c.match(/[0-9]+/g);if(!m||m.length<3)return '';var l=(0.299*+m[0]+0.587*+m[1]+0.114*+m[2])/255;return l<0.5?'dark':'light';}catch(e){return ''}})()"

    func updateThemeFromPage() {
        guard let webView = webView else { return }
        webView.evaluateJavaScript(WebViewController.themeLumaScript) { [weak self] value, _ in
            guard let self = self, let mode = value as? String, !mode.isEmpty else { return }
            let light = (mode == "dark")
            if self.statusBarLight != light {
                self.statusBarLight = light
                self.setNeedsStatusBarAppearanceUpdate()
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.98, green: 0.95, blue: 0.87, alpha: 1)

        let port = LocalServer.shared.start()
        guard port != 0 else {
            showLoadError()
            return
        }

        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .default()
        config.userContentController.add(self, name: "mighty")
        config.userContentController.addUserScript(
            WKUserScript(source: WebViewController.safeAreaScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        config.userContentController.addUserScript(
            WKUserScript(source: WebViewController.themeWatchScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )
        config.userContentController.addUserScript(
            WKUserScript(source: WebViewController.inputPickScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.98, green: 0.95, blue: 0.87, alpha: 1)
        webView.scrollView.backgroundColor = UIColor(red: 0.98, green: 0.95, blue: 0.87, alpha: 1)
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        view.addSubview(webView)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.topAnchor.constraint(equalTo: view.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        bridge = MightyBridge(host: self)
        if let url = URL(string: LocalServer.shared.baseURL + "/index.html") {
            webView.load(URLRequest(url: url))
        }
    }

    private func showLoadError() {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.numberOfLines = 0
        label.textAlignment = .center
        label.textColor = UIColor(red: 0.09, green: 0.09, blue: 0.07, alpha: 1)
        label.font = UIFont.systemFont(ofSize: 17, weight: .medium)
        label.text = "The notepad could not start.\nPlease close the app and open it again."
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 28),
            label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -28)
        ])
    }

    // MARK: - Callbacks to the web page

    private func jsString(_ s: String) -> String {
        var out = "'"
        for scalar in s.unicodeScalars {
            switch scalar {
            case "'": out += "\\'"
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "'"
    }

    func eval(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func callback(_ fn: String, _ args: [String]) {
        let parts = args.map { jsString($0) }.joined(separator: ", ")
        eval("window.\(fn) && window.\(fn)(\(parts))")
    }

    func onBioResult(_ value: String) {
        eval("window.onBioResult && window.onBioResult(\(jsString(value)))")
    }

    // MARK: - WKUIDelegate (the synchronous bridge uses prompt())

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo?,
        completionHandler: @escaping (String?) -> Void
    ) {
        if prompt.hasPrefix("MNB:"), let bridge = bridge {
            let json = String(prompt.dropFirst(4))
            guard let data = json.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  let name = arr.first as? String else {
                completionHandler("")
                return
            }
            let args = Array(arr.dropFirst())
            completionHandler(bridge.handle(name, args))
            return
        }
        completionHandler(defaultText ?? "")
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo?,
        completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo?,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if let host = url.host, host == "127.0.0.1" || host == "localhost" {
            decisionHandler(.allow)
            return
        }
        if scheme == "about" || scheme == "blob" || scheme == "data" || scheme == "javascript" {
            decisionHandler(.allow)
            return
        }
        if scheme == "http" || scheme == "https" || scheme == "mailto" || scheme == "tel" {
            if navigationAction.navigationType == .linkActivated || navigationAction.targetFrame == nil {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if let url = URL(string: LocalServer.shared.baseURL + "/index.html") {
            webView.load(URLRequest(url: url))
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any], let type = body["type"] as? String, type == "theme" {
            updateThemeFromPage()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        updateThemeFromPage()
    }

    // MARK: - Pickers

    func presentFolderPicker() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pendingImport = .folderPick
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.folder], asCopy: false)
            picker.delegate = self
            picker.allowsMultipleSelection = false
            picker.modalPresentationStyle = .formSheet
            self.present(picker, animated: true, completion: nil)
        }
    }

    func presentImportPicker(_ kind: PendingImport, types: [UTType] = [UTType.item]) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pendingImport = kind
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
            picker.delegate = self
            picker.allowsMultipleSelection = false
            self.present(picker, animated: true, completion: nil)
        }
    }

    func presentExportPicker(fileURL: URL, name: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pendingExportName = name
            let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
            picker.delegate = self
            self.present(picker, animated: true, completion: nil)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else {
            documentPickerWasCancelled(controller)
            return
        }
        let mode = pendingImport
        pendingImport = .none

        if mode == .folderPick {
            let scoped = url.startAccessingSecurityScopedResource()
            bridge.storeFolder(url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            callback("mightyFolderPicked", [url.lastPathComponent])
            return
        }

        if case .mediaInput(let target) = mode {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            let key = "pick-" + UUID().uuidString
            let att = MightyPaths.attachmentURL(key)
            try? fm.removeItem(at: att)
            do {
                try fm.copyItem(at: url, to: att)
            } catch {
                return
            }
            let name = url.lastPathComponent
            let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            fillInput(target: target, name: name, key: key, mime: mime)
            return
        }

        if mode == .none {
            // Export picker finished.
            let name = pendingExportName
            pendingExportName = ""
            callback("mightyFileSaved", [name])
            return
        }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let dest = MightyPaths.pickedFile
        try? fm.removeItem(at: dest)
        do {
            try fm.copyItem(at: url, to: dest)
        } catch {
            if mode == .storeFile {
                callback("mightyPickedFileInfo", ["", "-1"])
            } else if mode == .backupFile {
                callback("mightyBackupFilePicked", [""])
            }
            return
        }
        let name = url.lastPathComponent
        try? name.write(to: MightyPaths.pickedName, atomically: true, encoding: .utf8)
        let size = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? -1
        if mode == .storeFile {
            callback("mightyPickedFileInfo", [name, String(size)])
        } else if mode == .backupFile {
            callback("mightyBackupFilePicked", [name])
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let mode = pendingImport
        pendingImport = .none
        if mode == .storeFile {
            callback("mightyPickedFileInfo", ["", "-1"])
        } else if mode == .backupFile {
            callback("mightyBackupFilePicked", [""])
        } else if mode == .folderPick {
            callback("mightyFolderPicked", [""])
        } else if !pendingExportName.isEmpty {
            pendingExportName = ""
            callback("mightyFileSaved", [""])
        }
    }

    func finishExport(_ selectedName: String) {
        callback("mightyFileSaved", [selectedName])
    }

    // MARK: - Adding photos, videos and files to a page

    /// Called when the page's Add file / Attach image / cover button is tapped.
    /// The Android app opens the phone's picker for these buttons; here the same happens
    /// without the browser's camera menu.
    func presentAttachmentSource(for kind: String) {
        let k = kind.trimmingCharacters(in: .whitespaces)
        // TEXT -> MP4 reads a sealed .txt file, so it only opens the Files picker.
        if k == "text/plain" || k == ".txt" || k == "text/*" {
            presentImportPicker(.storeFile, types: [.plainText, .text])
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pendingMediaKind = k
            let allowVideo = (k == "noteFileInput" || k == "video/*")
            let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
            sheet.addAction(UIAlertAction(title: allowVideo ? "Photos & Videos" : "Photo Library", style: .default) { _ in
                self.presentPhotoPicker(allowVideo: allowVideo)
            })
            sheet.addAction(UIAlertAction(title: "Choose Files", style: .default) { _ in
                if k == "noteFileInput" {
                    self.presentImportPicker(.storeFile, types: [.item])
                } else if k == "video/*" {
                    self.presentImportPicker(.storeFile, types: [.movie, .video])
                } else if k == "image/*" {
                    self.presentImportPicker(.storeFile, types: [.image])
                } else {
                    self.presentImportPicker(.mediaInput(k), types: [.image])
                }
            })
            sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                self.pendingMediaKind = ""
                if k == "image/*" || k == "video/*" {
                    self.callback("mightyPickedFileInfo", ["", "-1"])
                }
            })
            if let pop = sheet.popoverPresentationController {
                pop.sourceView = self.view
                pop.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            self.present(sheet, animated: true, completion: nil)
        }
    }

    /// Kinds that hand the picked file back to the page through mightyPickedFileInfo
    /// (Add file on a Files page, and the Convert jobs that pick a picture or a video).
    private func mediaUsesPickedFile(_ kind: String) -> Bool {
        return kind == "noteFileInput" || kind == "image/*" || kind == "video/*"
    }

    private func mediaIsImageOnly(_ kind: String) -> Bool {
        return kind == "noteImageInput" || kind == "coverInput" || kind == "image/*"
    }

    private func presentPhotoPicker(allowVideo: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var cfg = PHPickerConfiguration(photoLibrary: .shared())
            cfg.filter = allowVideo ? .any(of: [.images, .videos]) : .images
            cfg.selectionLimit = 1
            cfg.preferredAssetRepresentationMode = .current
            let picker = PHPickerViewController(configuration: cfg)
            picker.delegate = self
            self.present(picker, animated: true, completion: nil)
        }
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let target = pendingMediaKind
        pendingMediaKind = ""
        picker.dismiss(animated: true) { [weak self] in
            guard let self = self, !target.isEmpty else { return }
            guard let provider = results.first?.itemProvider else {
                if target == "image/*" || target == "video/*" {
                    self.callback("mightyPickedFileInfo", ["", "-1"])
                }
                return
            }
            let isFile = self.mediaUsesPickedFile(target)
            let types = provider.registeredTypeIdentifiers
            let typeId: String?
            if self.mediaIsImageOnly(target) {
                typeId = types.first(where: { UTType($0)?.conforms(to: .image) == true }) ?? types.first
            } else if target == "video/*" {
                typeId = types.first(where: { UTType($0)?.conforms(to: .movie) == true }) ?? types.first
            } else {
                typeId = types.first
            }
            guard let tid = typeId else { return }
            let ut = UTType(tid)
            let ext = ut?.preferredFilenameExtension ?? "dat"
            let base = provider.suggestedName ?? (isFile ? "file" : "image")
            let name = base.contains(".") ? base : base + "." + ext
            let mime = ut?.preferredMIMEType ?? "application/octet-stream"
            provider.loadFileRepresentation(forTypeIdentifier: tid) { [weak self] url, _ in
                guard let self = self, let url = url else { return }
                let fm = FileManager.default
                let tmp = MightyPaths.appSupport.appendingPathComponent("pick-" + UUID().uuidString)
                do {
                    try? fm.removeItem(at: tmp)
                    try fm.copyItem(at: url, to: tmp)
                } catch {
                    return
                }
                let size = (try? fm.attributesOfItem(atPath: tmp.path)[.size] as? NSNumber)?.int64Value ?? -1
                DispatchQueue.main.async {
                    if isFile {
                        let dest = MightyPaths.pickedFile
                        try? fm.removeItem(at: dest)
                        do {
                            try fm.moveItem(at: tmp, to: dest)
                        } catch {
                            return
                        }
                        try? name.write(to: MightyPaths.pickedName, atomically: true, encoding: .utf8)
                        self.callback("mightyPickedFileInfo", [name, String(size)])
                    } else {
                        let key = "pick-" + UUID().uuidString
                        let att = MightyPaths.attachmentURL(key)
                        try? fm.removeItem(at: att)
                        do {
                            try fm.moveItem(at: tmp, to: att)
                        } catch {
                            return
                        }
                        self.fillInput(target: target, name: name, key: key, mime: mime)
                    }
                }
            }
        }
    }

    func fillInput(target: String, name: String, key: String, mime: String) {
        let js = "window.__mnFillInput && window.__mnFillInput(\(jsString(target)), \(jsString(name)), \(jsString(key)), \(jsString(mime)))"
        eval(js)
    }

    // MARK: - Sharing and Face ID

    @discardableResult
    func presentShare(items: [Any]) -> Bool {
        var done = false
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                sem.signal()
                return
            }
            let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
            if let pop = vc.popoverPresentationController {
                pop.sourceView = self.view
                pop.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.maxY - 60, width: 1, height: 1)
                pop.permittedArrowDirections = []
            }
            self.present(vc, animated: true, completion: nil)
            done = true
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 2)
        return done
    }

    func authenticateBiometric() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let ctx = LAContext()
            var err: NSError?
            let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
            guard ctx.canEvaluatePolicy(policy, error: &err) else {
                self.onBioResult("error:no fingerprint enrolled")
                return
            }
            ctx.evaluatePolicy(policy, localizedReason: "Unlock The Mighty Notepad") { success, error in
                DispatchQueue.main.async {
                    if success {
                        self.onBioResult("ok")
                        return
                    }
                    if let laError = error as? LAError {
                        switch laError.code {
                        case .authenticationFailed:
                            self.onBioResult("retry")
                        case .userCancel, .systemCancel, .appCancel:
                            self.onBioResult("cancel")
                        default:
                            self.onBioResult("error:not recognized")
                        }
                    } else {
                        self.onBioResult("error:not recognized")
                    }
                }
            }
        }
    }

    // MARK: - Private screen overlay

    func updatePrivateOverlay() {
        let active = UIApplication.shared.applicationState == .active
        if active || !secureScreen {
            blurView?.removeFromSuperview()
            blurView = nil
            return
        }
        guard blurView == nil else { return }
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .dark))
        blur.frame = view.bounds
        blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(blur)
        blurView = blur
    }
}
