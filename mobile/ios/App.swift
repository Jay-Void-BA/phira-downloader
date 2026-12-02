import UIKit
import WebKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].path
        let caPath = Bundle.main.path(forResource: "cacert", ofType: "pem")

        let port: Int32 = docsDir.withCString { dirPtr in
            if let ca = caPath {
                return ca.withCString { caPtr in
                    phira_start_server(dirPtr, caPtr, 18080, 4, 4)
                }
            }
            return phira_start_server(dirPtr, nil, 18080, 4, 4)
        }

        let vc = MainViewController(serverPort: port)
        let win = UIWindow(frame: UIScreen.main.bounds)
        win.backgroundColor = UIColor(red: 11/255, green: 15/255, blue: 23/255, alpha: 1)
        win.rootViewController = vc
        win.makeKeyAndVisible()
        self.window = win
        return true
    }
}

final class MainViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    private let serverPort: Int32
    private var webView: WKWebView!
    private var activeDownloads: [ObjectIdentifier: URL] = [:]

    init(serverPort: Int32) {
        self.serverPort = serverPort
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        let bg = UIColor(red: 11/255, green: 15/255, blue: 23/255, alpha: 1)
        view.backgroundColor = bg

        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []

        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isOpaque = false
        webView.backgroundColor = bg
        webView.scrollView.backgroundColor = bg
        webView.navigationDelegate = self
        webView.uiDelegate = self

        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        if serverPort > 0, let url = URL(string: "http://127.0.0.1:\(serverPort)/") {
            webView.load(URLRequest(url: url))
        } else {
            webView.loadHTMLString(
                "<html><body style='background:#0b0f17;color:#f87171;font-family:-apple-system;padding:32px'><h2>Zig 后端启动失败</h2><p>请重启应用重试。</p></body></html>",
                baseURL: nil
            )
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        if let url = navigationAction.request.url,
           let host = url.host,
           host != "127.0.0.1" && host != "localhost" {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if let httpResp = navigationResponse.response as? HTTPURLResponse {
            let disp = httpResp.value(forHTTPHeaderField: "Content-Disposition") ?? ""
            let mime = httpResp.mimeType ?? ""
            if disp.lowercased().contains("attachment")
                || mime == "application/zip"
                || mime == "application/octet-stream" {
                decisionHandler(.download)
                return
            }
        }
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            UIApplication.shared.open(url)
        }
        return nil
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let dir = FileManager.default.temporaryDirectory
        let safeName = suggestedFilename.isEmpty ? "phira-download.zip" : suggestedFilename
        let dest = dir.appendingPathComponent(safeName)
        try? FileManager.default.removeItem(at: dest)
        activeDownloads[ObjectIdentifier(download)] = dest
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        guard let fileUrl = activeDownloads.removeValue(forKey: key) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let sheet = UIActivityViewController(activityItems: [fileUrl], applicationActivities: nil)
            if let pop = sheet.popoverPresentationController {
                pop.sourceView = self.view
                pop.sourceRect = CGRect(x: self.view.bounds.midX, y: self.view.bounds.midY, width: 1, height: 1)
            }
            self.present(sheet, animated: true)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        activeDownloads.removeValue(forKey: ObjectIdentifier(download))
    }
}
