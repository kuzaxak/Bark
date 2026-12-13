// Licensed under GPL-3.0. See LICENSE.
//
//  DefaultBrowser.swift
//  NookUI
//
//  Whether macOS opens web links in Nook and the request to make it.
//

#if os(macOS)
import AppKit

@MainActor
public enum DefaultBrowser {
    public static var isNook: Bool {
        guard let handler = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!) else { return false }
        return Bundle(url: handler)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// macOS asks the person to confirm before it changes the default browser; `completion` gets
    /// whether Nook is the default afterwards.
    public static func makeNook(completion: @escaping @MainActor (Bool) -> Void) {
        let app = Bundle.main.bundleURL
        NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { _ in
            Task { @MainActor in
                // Changing the http handler usually moves https with it; only ask again if not.
                guard !isNook else { return completion(true) }
                NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "https") { _ in
                    Task { @MainActor in completion(isNook) }
                }
            }
        }
    }
}

#endif
