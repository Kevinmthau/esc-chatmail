import Foundation

/// How much longer `body` takes on `large` than on `small`, for a growth-ratio test of a step that
/// reads a sender's text: about 4 for a linear step at four times the input, about 16 for a
/// quadratic one, so a test bounds it at 8. A ratio and not a time, so it holds on a slower or
/// busier machine.
///
/// The call count is chosen so the small input's run takes at least `minimumRunSeconds` (each run
/// is then well above the clock's noise and a scheduler's hiccup, even for a step that takes
/// microseconds), the two inputs are timed interleaved, and the fastest of `rounds` of each is
/// kept, so a busy moment slows one round and not the answer. A quadratic step under a
/// revert-check is called once a run, whatever its input.
func growthRatio<Input>(
    small: Input,
    large: Input,
    minimumRunSeconds: TimeInterval = 0.05,
    rounds: Int = 7,
    _ body: (Input) -> Void
) -> Double {
    var calls = 1
    while true {
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<calls { body(small) }
        if ProcessInfo.processInfo.systemUptime - start >= minimumRunSeconds { break }
        calls *= 2
    }
    func time(_ input: Input) -> TimeInterval {
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<calls { body(input) }
        return ProcessInfo.processInfo.systemUptime - start
    }
    var fastestSmall = TimeInterval.infinity
    var fastestLarge = TimeInterval.infinity
    for _ in 0..<rounds {
        fastestSmall = min(fastestSmall, time(small))
        fastestLarge = min(fastestLarge, time(large))
    }
    print("growthRatio: \(calls) calls, n \(fastestSmall) s, 4n \(fastestLarge) s")
    return fastestLarge / fastestSmall
}
