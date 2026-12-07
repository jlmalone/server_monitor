import Dispatch
import Foundation
import Network

func emit(status: String, expensive: Bool? = nil, constrained: Bool? = nil) {
    let lowData = expensive.flatMap { metered in constrained.map { metered || $0 } }
    let result: [String: Any] = [
        "status": status,
        "expensive": expensive.map { $0 as Any } ?? NSNull(),
        "constrained": constrained.map { $0 as Any } ?? NSNull(),
        "lowData": lowData.map { $0 as Any } ?? NSNull(),
    ]
    let data = try! JSONSerialization.data(withJSONObject: result, options: .sortedKeys)
    print(String(decoding: data, as: UTF8.self))
}

let monitor = NWPathMonitor()
let queue = DispatchQueue(label: "server-monitor.network-status")

// Deliver the first update or timeout on the same serial queue, then exit.
queue.asyncAfter(deadline: .now() + .seconds(2)) {
    emit(status: "unknown")
    exit(1)
}
monitor.pathUpdateHandler = { path in
    if path.status == .satisfied {
        emit(status: "available", expensive: path.isExpensive, constrained: path.isConstrained)
    } else {
        emit(status: "offline")
    }
    exit(0)
}
monitor.start(queue: queue)
dispatchMain()
