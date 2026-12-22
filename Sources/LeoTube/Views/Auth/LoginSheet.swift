import SwiftUI
import WebKit
import YTMusicKit

/// Google sign-in in an embedded browser sharing the app's WebKit session.
struct LoginSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var loading = true
    @State private var finishing = false
    @State private var error: String?
    /// Changed to start over after an error.
    @State private var attempt = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sign in to YouTube Music").font(.system(size: 14, weight: .bold))
                    Text("Your account stays on this Mac — LeoTube talks to Google directly.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                if loading || finishing { ProgressView().controlSize(.small) }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()
            SignInWebView(dataStore: app.auth.dataStore, loading: $loading, error: $error) {
                guard !finishing else { return }
                finishing = true
                Task { await app.didSignIn() }
            }
            .id(attempt)
            .overlay {
                if let error {
                    ErrorView(message: error) {
                        self.error = nil
                        attempt += 1
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        }
        .frame(width: 520, height: 700)
    }
}

private struct SignInWebView: NSViewRepresentable {
    let dataStore: WKWebsiteDataStore
    @Binding var loading: Bool
    @Binding var error: String?
    var onSignedIn: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = dataStore
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.customUserAgent = YTMusicClient.userAgent
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        web.load(URLRequest(url: AuthManager.signInURL))
        context.coordinator.startObserving(dataStore.httpCookieStore)
        return web
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKHTTPCookieStoreObserver {
        let parent: SignInWebView
        private var done = false
        private weak var store: WKHTTPCookieStore?

        init(_ parent: SignInWebView) { self.parent = parent }

        func startObserving(_ store: WKHTTPCookieStore) {
            self.store = store
            store.add(self)
        }

        deinit { store?.remove(self) }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.loading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
            if PlayerEngine.debug {
                webView.evaluateJavaScript("navigator.userAgent + ' | ' + document.title + ' | ' + document.body.innerText.slice(0, 300)") { r, _ in
                    NSLog("[login] finished %@ :: %@", webView.url?.absoluteString ?? "-", String(describing: r ?? ""))
                }
            }
            if webView.url?.host()?.contains("music.youtube.com") == true { check(webView.configuration.websiteDataStore.httpCookieStore) }
        }

        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { check(cookieStore) }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }

        private func failed(_ error: Error) {
            let e = error as NSError
            // Replaced by another page, which is still loading.
            if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled || e.domain == "WebKitErrorDomain" && e.code == 102 { return }
            parent.loading = false
            if !done { parent.error = error.localizedDescription }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

        /// Links that open a new window ("Learn more", some two-step sign-ins)
        /// open here: there is no other window for them.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            webView.load(action.request)
            return nil
        }

        private func check(_ store: WKHTTPCookieStore) {
            store.getAllCookies { [weak self] cookies in
                guard let self, !self.done else { return }
                if AuthManager.isSession(cookies) {
                    self.done = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.parent.onSignedIn() }
                }
            }
        }
    }
}

struct NewPlaylistSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var description = ""
    @State private var privacy = "PRIVATE"

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(Theme.accentGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("New Playlist").font(.system(size: 18, weight: .bold))
                    if let first = app.pendingPlaylist.items.first {
                        let count = app.pendingPlaylist.items.count
                        Group {
                            if app.pendingPlaylist.continuation != nil { Text("Starting with all the songs in this list") }
                            else if count == 1 { Text("Starting with “\(first.title)”") }
                            else { Text("Starting with \(count) songs") }
                        }
                            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Form {
                TextField("Title", text: $title)
                TextField("Description", text: $description, axis: .vertical).lineLimit(2...4)
                Picker("Privacy", selection: $privacy) {
                    Text("Private").tag("PRIVATE")
                    Text("Unlisted").tag("UNLISTED")
                    Text("Public").tag("PUBLIC")
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create") {
                    app.createPlaylist(title: title, description: description, privacy: privacy)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.glassProminent)
                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}
