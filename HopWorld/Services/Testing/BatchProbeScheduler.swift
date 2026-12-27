import Darwin
import Foundation

/// 一批节点共用一个临时核心。同时握手才吃 CPU；多出来的节点只是躺在配置里。
/// 空闲的 8 核及以上仍用 16。核更少，或 1 分钟负载超过核数的 75%，下一批就减半。
enum ProbeLoadBudget {
    static func plan(requestedConcurrency: Int, cores: Int, oneMinuteLoad: Double) -> (concurrency: Int, batchSize: Int) {
        let cores = max(1, cores)
        var budget = min(16, max(2, cores * 2))
        if oneMinuteLoad > Double(cores) * 0.75 {
            budget = max(2, budget / 2)
        }
        let concurrency = min(budget, max(1, requestedConcurrency))
        let batchSize = min(budget * 2, max(min(budget, 16), concurrency * 2))
        return (concurrency, batchSize)
    }

    static func plan(requestedConcurrency: Int) -> (concurrency: Int, batchSize: Int) {
        var sample = [Double](repeating: 0, count: 1)
        let load = getloadavg(&sample, 1) == 1 ? sample[0] : 0
        return plan(
            requestedConcurrency: requestedConcurrency,
            cores: ProcessInfo.processInfo.activeProcessorCount,
            oneMinuteLoad: load
        )
    }
}

enum BatchProbeScheduler {
    /// Refill the next slot as soon as any probe completes. The caller's task
    /// owns all probes, so pause/cancel also cancels DNS, sockets and curl.
    @MainActor
    static func run<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        concurrency: Int,
        operation: @escaping @Sendable (Input) async -> Output?,
        onResult: @MainActor (Output) -> Void
    ) async {
        guard !Task.isCancelled else { return }
        await withTaskGroup(of: Output?.self) { group in
            var next = 0
            func enqueue() {
                guard next < inputs.count, !Task.isCancelled else { return }
                let input = inputs[next]
                next += 1
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    let result = await operation(input)
                    return Task.isCancelled ? nil : result
                }
            }
            for _ in 0..<min(max(1, concurrency), inputs.count) { enqueue() }
            while let result = await group.next() {
                guard !Task.isCancelled else { group.cancelAll(); break }
                if let result { onResult(result) }
                enqueue()
            }
        }
    }
}
