// The names the node reads from each request's Host header, which run on the event loop for every request of a page's burst (#271).
import DevsiteNodeApi
import Testing

@Test(arguments: [
    ("web.internal", "web"),
    ("web.localhost", "web"),
    ("Web.Internal:8443", "web"),
    ("my-app.internal:443", "my-app"),
    ("a.localhost:5173", "a"),
])
func `project name reads the name of an internal or localhost host`(host: String, name: String) {
    #expect(projectName(ofHost: host) == name)
}

@Test(arguments: [
    nil, "", "internal", ".internal", "web.internal:", "web.internal:80x", "web.internal:x80",
    "a.b.internal", "a:b.internal", "web.example", "web.internal.example", "-web.internal",
    "web-.internal", "web_app.internal", "127.0.0.1:47380", "[::1]:443",
    String(repeating: "a", count: 64) + ".internal",
])
func `project name refuses any other host`(host: String?) {
    #expect(projectName(ofHost: host) == nil)
}

@Test(arguments: [
    ("web.internal:8443", "web.internal"),
    ("web.internal", "web.internal"),
    ("web.internal:", "web.internal:"),
    ("[fd7a::1]:443", "[fd7a::1]"),
])
func `hostname drops only a numeric port`(host: String, name: String) {
    #expect(hostname(of: host) == name)
}
