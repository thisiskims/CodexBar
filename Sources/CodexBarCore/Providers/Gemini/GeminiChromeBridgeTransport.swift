import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(macOS)
import AppKit
#endif

/// Runs Gemini app usage queries inside an open Chrome tab on gemini.google.com.
///
/// Google sends cookie-authenticated requests from CodexBar's own HTTP client to its /sorry check after a while,
/// while the same request from Chrome keeps working. When Chrome is running with a Gemini tab and
/// "Allow JavaScript from Apple Events" is on, the query runs in that tab; otherwise it falls back to `fallback`.
struct GeminiChromeBridgeTransport: ProviderHTTPTransport {
    private static let log = CodexBarLog.logger("gemini-chrome-bridge")
    private static let chromeBundleID = "com.google.Chrome"
    private static let host = "gemini.google.com"

    let fallback: any ProviderHTTPTransport

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        if let url = request.url, Self.handles(url, method: request.httpMethod),
           let result = await Self.fetchInChrome(url),
           let response = HTTPURLResponse(
               url: url,
               statusCode: result.status,
               httpVersion: "HTTP/1.1",
               headerFields: ["Content-Type": "application/json"])
        {
            Self.log.debug("Gemini usage fetched through Chrome", metadata: ["status": "\(result.status)"])
            return (Data(result.body.utf8), response)
        }
        return try await self.fallback.data(for: request)
    }

    static func handles(_ url: URL, method: String?) -> Bool {
        (method ?? "GET") == "GET" && url.host == self.host && url.path.hasSuffix("/executeQuery")
    }

    /// Same-origin synchronous XHR so `execute javascript` can return the response; the URL travels as base64
    /// to keep the AppleScript and JavaScript string literals free of quotes.
    static func javascript(for url: URL) -> String {
        var relative = url.path
        if let query = url.query { relative += "?" + query }
        let encoded = Data(relative.utf8).base64EncodedString()
        return "(function(){try{var x=new XMLHttpRequest();x.open('GET',atob('\(encoded)'),false);"
            + "x.setRequestHeader('Accept','application/json');x.send();"
            + "return JSON.stringify({status:x.status,body:x.responseText});}"
            + "catch(e){return JSON.stringify({status:0,body:String(e)});}})()"
    }

    static func appleScript(for url: URL) -> String {
        """
        tell application id "\(self.chromeBundleID)"
          repeat with w in windows
            repeat with t in tabs of w
              if (URL of t) starts with "https://\(self.host)/" then
                return execute t javascript "\(self.javascript(for: url))"
              end if
            end repeat
          end repeat
        end tell
        return ""
        """
    }

    private static func fetchInChrome(_ url: URL) async -> (status: Int, body: String)? {
        #if os(macOS)
        // Never launch Chrome just for a background refresh.
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: self.chromeBundleID).isEmpty else {
            return nil
        }
        do {
            let result = try await SubprocessRunner.run(
                binary: "/usr/bin/osascript",
                arguments: ["-e", self.appleScript(for: url)],
                environment: ProcessInfo.processInfo.environment,
                timeout: 20,
                maxOutputBytes: 4 * 1024 * 1024,
                label: "gemini-chrome-bridge")
            let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !output.isEmpty,
                  let object = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
                  let status = object["status"] as? Int, status > 0,
                  let body = object["body"] as? String
            else {
                self.log.debug("Chrome has no usable Gemini tab; using the cookie request")
                return nil
            }
            return (status, body)
        } catch {
            // Typically Chrome's "Allow JavaScript from Apple Events" is off or Automation access was denied.
            self.log.info(
                "Chrome bridge unavailable; using the cookie request",
                metadata: ["error": String(describing: error).prefix(200).description])
            return nil
        }
        #else
        return nil
        #endif
    }
}
