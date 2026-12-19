// How the node reads JSON from outside: the size cap of a body, and an integer in it.
import Foundation

/// A registration is a few hundred bytes; the cap keeps a stray client from filling the node's memory.
package let maxBody = 64 * 1024

/// A JSON integer, never a boolean, which JSONSerialization also reads as a number.
package func jsonInt(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number as? Int
}
