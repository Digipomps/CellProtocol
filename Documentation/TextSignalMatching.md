# Text signal matching, ranking and fulfilled-purpose weights

Last verified against code: 2026-12-07 (`Sources/CellBase/PurposeAndInterest/TextSignalMatcher.swift`,
`SignalMatchRanker.swift`, `FulfilledPurposeWeightPolicy.swift`).

CellBase has one general signal matcher. It turns a piece of text and the
owner's Perspective context into a decision: act, ask, or admit the gap. It
knows no capabilities, no surfaces and no cells. Butler Chat in CellScaffold is
its first user and supplies its own lexicon; it has no matcher of its own.

Nothing here grants access. A match only ranks. The caller still owns the
action, and every action still passes the cell's own authorization.

## The three parts

| Part | Type | What it does |
|---|---|---|
| Text evidence | `TextSignalMatcher` | Normalises text (æ/ø/å folded, punctuation dropped), matches lexicon terms by prefix so Norwegian inflection and compounds hit the same term, guards against negation, and returns ranked `TextSignalMatch` values with the words that produced each score. |
| Decision | `SignalMatchRanker` | Combines text matches with `ContextSignal` values (known entity, state, active purpose, fulfilled purpose) under a `SignalMatchPolicy` and returns `.act`, `.ask` with options, or `.unknown`. |
| Habit | `FulfilledPurposeWeighting` | Keeps a weight per purpose the owner has fulfilled and turns the weights into context signals. |

A target is an opaque string: a purposeRef, a capability id, any stable key
(`TextSignalTerm.targetRef`).

## Rules the ranker keeps

1. No text evidence, no suggestion. Context for a target the text does not
   mention changes nothing.
2. Context can lift a candidate past the text winner (`contextBoost`) and lower
   the text score it needs (`thresholdRelief`, at most to half by default).
3. It acts only when both hold: strength (text score divided by the required
   score) is at least `actStrength` (1.25), and the lead over the runner-up is
   at least `actMargin` (0.3). `policy.strict()` raises the strength to 2.0 for
   actions that cannot be undone.
4. Otherwise, when strength is at least `askStrength` (0.5), it asks: the best
   candidate first, then the closest alternatives with enough text evidence of
   their own, `maxOptions` (3) in all. The caller adds "none of these".
5. Below that the answer is `.unknown`.

## How a fulfilled purpose is weighted

`FulfilledPurposeWeightPolicy.standard`:

| Event | Effect |
|---|---|
| First fulfilment | weight 0.5 |
| Each later fulfilment | adds 0.25 of what is left up to 1 (0.5, 0.625, 0.719, ...) |
| Time without fulfilment | halves every 30 days; each fulfilment stretches the half-life by 50 % |
| Below 0.05 | removed; nothing is kept forever |
| Accepted, outcome not known | counts half |
| Corrected by the owner | weight halved |
| Suggestion shown | never counts; there is no observation for it |

An observation id makes the update idempotent: the same id never moves the
weight twice. Time is passed in; nothing reads the clock.

## Where the numbers come from

The defaults were chosen by simulation over six usage patterns with real text
evidence (HAVEN purpose-driven development task
`PDD_perspective-i-butler-tolkning_2026-12-06`, note T7). They are policy
values, not constants in the algorithm: pass another policy to change them.
They have not yet been confirmed on real usage.

## Tests

`TextSignalMatcherTests`, `SignalMatchRankerTests`,
`FulfilledPurposeWeightingTests` in `Tests/CellBaseTests`.
