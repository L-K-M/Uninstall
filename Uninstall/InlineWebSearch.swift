import AppKit
import SwiftUI
import WebKit

struct InlineWebSearch: View {
    let url: URL
    let close: () -> Void

    @State private var status: SearchPage.Status = .loading
    @State private var attempt = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Web Results").font(.subheadline.weight(.semibold))
                Spacer()
                Link("Open in Browser", destination: url)
                Button("Close", action: close)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Close Web Results")
            }

            if status == .failed {
                Text("The web search couldn’t load here.")
                    .foregroundStyle(.secondary)
                Button("Try Again") {
                    status = .loading
                    attempt = UUID()
                }
            } else {
                SearchPage(url: url, status: $status)
                    .id(attempt)
                    .frame(height: 340)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        if status == .loading {
                            ProgressView("Loading web results…")
                                .padding(12)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
            }
        }
    }
}

private struct SearchPage: NSViewRepresentable {
    enum Status {
        case loading
        case displayed
        case failed
    }

    let url: URL
    @Binding var status: Status

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url, timeoutInterval: 12))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(searchURL: url, status: $status)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let searchURL: URL
        private let status: Binding<Status>

        init(searchURL: URL, status: Binding<Status>) {
            self.searchURL = searchURL
            self.status = status
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url,
                  let scheme = url.scheme, ["https", "http"].contains(scheme) else { return .cancel }

            let isSearchPage = scheme == "https" && url.host == searchURL.host && url.path == searchURL.path
            if isSearchPage, action.targetFrame?.isMainFrame == true { return .allow }

            // Leave result destinations to the system browser after an explicit click.
            if action.navigationType == .linkActivated {
                NSWorkspace.shared.open(url)
            } else if action.targetFrame?.isMainFrame == true, status.wrappedValue == .loading {
                status.wrappedValue = .failed
            }
            return .cancel
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard response.isForMainFrame else { return .cancel }
            guard response.canShowMIMEType,
                  let httpResponse = response.response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                status.wrappedValue = .failed
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            status.wrappedValue = .displayed
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            showFailure(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: any Error) {
            showFailure(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            status.wrappedValue = .failed
        }

        private func showFailure(_ error: any Error) {
            guard (error as? URLError)?.code != .cancelled else { return }
            status.wrappedValue = .failed
        }
    }
}
