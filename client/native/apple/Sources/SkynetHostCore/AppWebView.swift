import WebKit

#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

private final class AppWebUIDelegate: NSObject, WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    #if os(macOS)
        func webView(
            _ webView: WKWebView,
            runOpenPanelWith parameters: WKOpenPanelParameters,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping ([URL]?) -> Void
        ) {
            let panel = NSOpenPanel()
            panel.canChooseFiles = true
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            let finish: (NSApplication.ModalResponse) -> Void = { response in
                completionHandler(response == .OK ? panel.urls : nil)
            }
            if let window = webView.window {
                panel.beginSheetModal(for: window, completionHandler: finish)
            } else {
                finish(panel.runModal())
            }
        }
    #endif

    #if os(iOS)
        func webView(
            _ webView: WKWebView,
            contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
            completionHandler: @escaping (UIContextMenuConfiguration?) -> Void
        ) {
            completionHandler(nil)
        }
    #endif
}

/// Shared WKWebView configured with native-app interaction semantics across macOS and iOS.
public final class AppWebView: WKWebView {
    private let uiHandler = AppWebUIDelegate()

    public override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        #if os(iOS)
            configuration.dataDetectorTypes = []
        #endif
        super.init(frame: frame, configuration: configuration)
        uiDelegate = uiHandler
        allowsLinkPreview = false
        allowsBackForwardNavigationGestures = false
        #if os(macOS)
            allowsMagnification = false
        #endif
    }

    public required init?(coder: NSCoder) { nil }

    #if os(macOS)
        private static let allowedMenuIdentifiers: Set<String> = [
            "WKMenuItemIdentifierCopy",
            "WKMenuItemIdentifierCut",
            "WKMenuItemIdentifierPaste",
            "WKMenuItemIdentifierPasteAndMatchStyle",
            "WKMenuItemIdentifierSelectAll",
            "WKMenuItemIdentifierUndo",
            "WKMenuItemIdentifierRedo",
        ]

        private static let allowedMenuActions: Set<Selector> = [
            #selector(NSText.copy(_:)),
            #selector(NSText.cut(_:)),
            #selector(NSText.paste(_:)),
            #selector(NSTextView.pasteAsPlainText(_:)),
            #selector(NSResponder.selectAll(_:)),
            Selector(("undo:")),
            Selector(("redo:")),
        ]

        public override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
            super.willOpenMenu(menu, with: event)
            Self.sanitizeContextMenu(menu)
        }

        public static func sanitizeContextMenu(_ menu: NSMenu) {
            for item in menu.items {
                if item.isSeparatorItem { continue }
                let identifierAllowed =
                    item.identifier.map {
                        allowedMenuIdentifiers.contains($0.rawValue)
                    } ?? false
                let actionAllowed =
                    item.action.map {
                        allowedMenuActions.contains($0)
                    } ?? false
                if !identifierAllowed && !actionAllowed {
                    menu.removeItem(item)
                }
            }
            while let first = menu.items.first, first.isSeparatorItem {
                menu.removeItem(first)
            }
            while let last = menu.items.last, last.isSeparatorItem {
                menu.removeItem(last)
            }
            var previousSeparator = false
            for item in menu.items {
                if item.isSeparatorItem {
                    if previousSeparator { menu.removeItem(item) }
                    previousSeparator = true
                } else {
                    previousSeparator = false
                }
            }
        }
    #endif
}
