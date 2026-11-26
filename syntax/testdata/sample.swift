// Größe: a comment with UTF-8 before code
import Foundation

/// A point.
@MainActor
public struct Point: Equatable {
    var x: Double = 0
    let label: String?

    init(x: Double, label: String? = nil) {
        self.x = x
        self.label = label
    }

    func length(scale: Double = 1.5) -> Double {
        return x * scale
    }

    static func origin() -> Point { Point(x: 0) }
}

protocol Shape {
    func area() -> Double
    var name: String { get }
}

enum Direction: Int {
    case north, south
}

extension Point: Shape {
    func area() -> Double { 0 }
    var name: String { "héllo \(label ?? "none")\n" }
}

final class Store<Item>: NSObject {
    private var items: [Item] = []

    func fetch(_ key: String) async throws -> Item? {
        guard let first = items.first else { return nil }
        if items.isEmpty == false { print("count: \(items.count)") }
        return first
    }
}

actor Counter {
    func bump() {}
}

typealias Handler = (Int) -> Void

func main() {
    let p = Point.origin()
    for i in 0..<3 where i > 0 { _ = p.length() }
}
