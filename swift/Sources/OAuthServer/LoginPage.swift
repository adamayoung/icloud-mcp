import Foundation

/// The sign-in page and the plain message pages, with headers that stop framing, caching and
/// referrer leaks. The HTML is the TypeScript server's, character for character.
enum LoginPage {
    struct Options {
        /// Sealed authorization request, posted back with the form.
        var request: String
        /// Where the browser goes after a successful sign-in. Shown to the user.
        var redirect: WebURL
        var clientName: String?
        var appleID: String?
        var error: String?
    }

    static func signIn(status: Int, _ options: Options) -> OAuthResponse {
        // CSP can't name an IPv6 address (Chromium drops the source and blocks the redirect), so
        // `[::1]` gets its scheme instead of its origin.
        let source =
            options.redirect.hostname.hasPrefix("[") ? "\(options.redirect.scheme):" : options.redirect.origin
        return html(status: status, formAction: "'self' \(source)", render(options))
    }

    /// A plain message page (expired link, rate limited...).
    static func message(
        status: Int, title: String, _ message: String, headers: [(name: String, value: String)] = []
    )
        -> OAuthResponse
    {
        var response = html(
            status: status,
            formAction: "'self'",
            page(title: title, body: "<h1>\(escape(title))</h1><p>\(escape(message))</p>")
        )
        response.headers.insert(contentsOf: headers, at: 0)
        return response
    }

    private static func html(status: Int, formAction: String, _ text: String) -> OAuthResponse {
        // form-action must allow the redirect target too: browsers apply it to the redirect after POST.
        OAuthResponse(
            status: status,
            headers: [
                (
                    name: "Content-Security-Policy",
                    value: "default-src 'none'; style-src 'unsafe-inline'; form-action \(formAction); "
                        + "frame-ancestors 'none'; base-uri 'none'"
                ),
                (name: "X-Frame-Options", value: "DENY"),
                (name: "Referrer-Policy", value: "no-referrer"),
                (name: "Cache-Control", value: "no-store"),
                (name: "X-Content-Type-Options", value: "nosniff"),
                (name: "Content-Type", value: "text/html; charset=utf-8"),
            ],
            body: Data(text.utf8)
        )
    }

    static func render(_ options: Options) -> String {
        let redirect = options.redirect
        let destination =
            redirect.isLoopback
            ? "<p class=\"warn\">You're signing in to an app on <strong>this computer</strong> "
                + "(\(escape(redirect.host))), such as Claude Code. Only continue if you started this "
                + "from that app just now.</p>"
            : "<p>After you sign in, you'll go back to <strong>\(escape(redirect.hostname))</strong>"
                + (options.clientName.map { " (\(escape($0)))" } ?? "") + ".</p>"
        let error = options.error.map { "<p class=\"error\" role=\"alert\">\(escape($0))</p>" } ?? ""

        return page(
            title: "Sign in to iCloud MCP",
            body: """
                <h1>Sign in to iCloud MCP</h1>
                <p>Let your agent read your iCloud Mail, Calendar and Contacts, and make changes (such as
                moving mail to Trash, saving drafts or editing events) only after you confirm a preview. Mail is
                never sent and never permanently deleted. Use an
                <a href="https://support.apple.com/en-us/102654" rel="noreferrer">app-specific password</a>,
                never your Apple Account password. You can revoke it any time at account.apple.com.</p>
                \(destination)
                \(error)
                <form method="post" action="login" autocomplete="on">
                  <input type="hidden" name="request" value="\(escape(options.request))">
                  <label for="apple_id">Apple ID</label>
                  <input id="apple_id" name="apple_id" type="email" autocomplete="username" required
                    maxlength="320" value="\(escape(options.appleID ?? ""))">
                  <label for="app_password">App-specific password</label>
                  <input id="app_password" name="app_password" type="password" autocomplete="current-password"
                    required maxlength="128" placeholder="xxxx-xxxx-xxxx-xxxx">
                  <button type="submit">Sign in</button>
                </form>
                <p class="small">Your password is checked with iCloud, then kept only inside encrypted tokens held
                by the app you're connecting. This server doesn't store it.</p>
                """
        )
    }

    private static func page(title: String, body: String) -> String {
        """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta name="robots" content="noindex">
        <title>\(escape(title))</title>
        <style>
          :root { color-scheme: light dark; --bg: #f5f5f7; --card: #fff; --fg: #1d1d1f; --muted: #6e6e73;
            --accent: #0071e3; --border: #d2d2d7; --error: #c9252d; --warn-bg: #fff4ce; }
          @media (prefers-color-scheme: dark) {
            :root { --bg: #000; --card: #1c1c1e; --fg: #f5f5f7; --muted: #98989d; --accent: #2997ff;
              --border: #38383a; --error: #ff6961; --warn-bg: #3a3000; }
          }
          * { box-sizing: border-box; }
          body { margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 16px;
            background: var(--bg); color: var(--fg);
            font: 16px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", system-ui, sans-serif; }
          main { width: 100%; max-width: 420px; background: var(--card); border-radius: 16px;
            padding: 28px; box-shadow: 0 2px 16px rgb(0 0 0 / 8%); }
          h1 { font-size: 1.4rem; margin: 0 0 12px; }
          p { margin: 0 0 14px; }
          a { color: var(--accent); }
          label { display: block; font-weight: 600; margin: 14px 0 6px; font-size: 0.95rem; }
          input { width: 100%; padding: 11px 12px; font: inherit; color: inherit; background: transparent;
            border: 1px solid var(--border); border-radius: 10px; }
          input:focus { outline: 2px solid var(--accent); outline-offset: 1px; }
          button { width: 100%; margin-top: 20px; padding: 12px; font: inherit; font-weight: 600;
            color: #fff; background: var(--accent); border: 0; border-radius: 10px; cursor: pointer; }
          .error { color: var(--error); font-weight: 600; }
          .warn { background: var(--warn-bg); padding: 10px 12px; border-radius: 10px; }
          .small { color: var(--muted); font-size: 0.85rem; margin: 18px 0 0; }
        </style>
        </head>
        <body><main>
        \(body)
        </main></body>
        </html>

        """
    }

    static func escape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}
