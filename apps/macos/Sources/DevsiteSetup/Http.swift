// The local HTTP calls of `doctor`, the setup, and `uninstall`: the devsite node and Caddy's admin API.
import Foundation

/// One HTTP answer: its status and body.
struct HttpAnswer {
    let status: Int
    let body: Data

    var succeeded: Bool {
        (200 ..< 300).contains(status)
    }

    func json() -> Any? {
        try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])
    }
}

/// A local call with no proxy, so the system's proxy settings never route a call to 127.0.0.1 elsewhere; nil when nothing answers in time.
func httpGet(_ url: String, seconds: Double) async -> HttpAnswer? {
    await httpGet(url, headers: [:], seconds: seconds)
}

func httpGet(_ url: String, headers: [String: String], seconds: Double) async -> HttpAnswer? {
    await httpSend(url, method: "GET", body: nil, headers: headers, seconds: seconds)
}

func httpPost(_ url: String, json body: Any, seconds: Double) async -> HttpAnswer? {
    let data = try? JSONSerialization.data(withJSONObject: body)
    return await httpSend(
        url, method: "POST", body: data, headers: ["content-type": "application/json"], seconds: seconds,
    )
}

func httpSend(
    _ url: String, method: String, body: Data?, headers: [String: String], seconds: Double,
) async -> HttpAnswer? {
    guard let target = URL(string: url) else { return nil }
    var request = URLRequest(url: target, timeoutInterval: seconds)
    request.httpMethod = method
    request.httpBody = body
    for (name, value) in headers {
        request.setValue(value, forHTTPHeaderField: name)
    }
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForResource = seconds
    let session = URLSession(configuration: config)
    defer { session.finishTasksAndInvalidate() }
    guard let (data, response) = try? await session.data(for: request),
          let http = response as? HTTPURLResponse else { return nil }
    return HttpAnswer(status: http.statusCode, body: data)
}
