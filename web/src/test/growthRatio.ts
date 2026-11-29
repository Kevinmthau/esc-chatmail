/**
 * How much longer `body` takes on the large input than on the small one, for a growth-ratio
 * test: about 4 for a linear step at four times the input, about 16 for a quadratic one. The call
 * count is chosen so the small input's run takes at least `minimumRunMs` (each run is then above
 * timer noise and scheduling), the two inputs are timed interleaved, and the best of `rounds` (seven) of
 * each is kept, so a busy moment slows one round and not the answer.
 */
export function growthRatio<T>(
  small: T,
  large: T,
  body: (input: T) => unknown,
  { minimumRunMs = 50, rounds = 7 }: { minimumRunMs?: number; rounds?: number } = {},
): number {
  let calls = 1
  for (;;) {
    const start = performance.now()
    for (let i = 0; i < calls; i++) body(small)
    if (performance.now() - start >= minimumRunMs) break
    calls *= 2
  }
  const time = (input: T): number => {
    const start = performance.now()
    for (let i = 0; i < calls; i++) body(input)
    return performance.now() - start
  }
  let bestSmall = Infinity
  let bestLarge = Infinity
  for (let round = 0; round < rounds; round++) {
    bestSmall = Math.min(bestSmall, time(small))
    bestLarge = Math.min(bestLarge, time(large))
  }
  return bestLarge / bestSmall
}
