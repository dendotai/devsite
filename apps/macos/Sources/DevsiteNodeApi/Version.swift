import Foundation

/// The program's version: the app's Info.plist holds it in a release (apps/macos/build.sh); outside the app, the npm package's version on `dev`.
package let devsiteVersion =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

/// Release versions as semantic-release writes them: major.minor.patch.
package func isOlder(_ first: String, _ second: String) -> Bool {
    func parts(_ version: String) -> [Int] {
        version.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "-" }.prefix(3)
            .map { Int($0.prefix { $0.isNumber }) ?? 0 }
    }
    let (x, y) = (parts(first), parts(second))
    for i in 0 ..< 3 {
        let diff = (i < x.count ? x[i] : 0) - (i < y.count ? y[i] : 0)
        if diff != 0 {
            return diff < 0
        }
    }
    return false
}
