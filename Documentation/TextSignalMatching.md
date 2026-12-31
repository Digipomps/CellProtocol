# Text signal matching, ranking and fulfilled-purpose weights

Last verified against code: 2026-12-31 (`Sources/CellBase/PurposeAndInterest/TextSignalMatcher.swift`,
`SignalMatchRanker.swift`, `FulfilledPurposeWeightPolicy.swift`,
`WordSenseResolver.swift`).

CellBase has one general signal matcher. It turns a piece of text and the
owner's Perspective context into a decision: act, ask, or admit the gap. It
knows no capabilities, no surfaces and no cells. Butler Chat in CellScaffold is
its first user and supplies its own lexicon; it has no matcher of its own.

Nothing here grants access. A match only ranks. The caller still owns the
action, and every action still passes the cell's own authorization.

## The parts

| Part | Type | What it does |
|---|---|---|
| Text evidence | `TextSignalMatcher` | Normalises text (æ/ø/å folded, punctuation dropped), matches lexicon terms by prefix so Norwegian inflection and compounds hit the same term, guards against negation, and returns ranked `TextSignalMatch` values with the words that produced each score. |
| Decision | `SignalMatchRanker` | Combines text matches with `ContextSignal` values (known entity, state, active purpose, fulfilled purpose) under a `SignalMatchPolicy` and returns `.act`, `.ask` with options, or `.unknown`. |
| Meaning | `WordSenseResolver` | Finds words that can mean several things (`AmbiguousWord`, pure data) and decides what they mean here, or what to ask. |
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

## A word with several meanings

"Gi henne nøkkelen" can be an errand or an access secret. `WordSenseResolver.readings`
returns one `WordSenseReading` per ambiguous word in the text: `.act` with the
meaning, or `.ask` with the options. It never returns `.unknown`.

1. The evidence is the other words in the text. A cue in the same sentence counts
   fully, in another sentence half.
2. Earlier messages, Perspective and earlier answers are context. They rank the
   meanings of a word that is in the text and never bring in one that is not.
   Earlier messages alone change the order of the options, not the outcome.
3. An answer is kept with `FulfilledPurposeWeighting` under
   `WordSenseReading.learningRef`: the word, the verb before it and the meaning,
   never a name or the message. After two equal answers the owner is not asked
   again for that verb. The weight fades (`WordSenseResolver.learningPolicy`,
   half-life one year), and a correction forgets it.
4. A meaning marked `isGuarded` does harm if it is taken for a harmless one.
   Beside it, the text must be twice as clear before another meaning is taken
   without asking, and Perspective alone is not enough. As soon as the text or
   an earlier message speaks for the guarded meaning, context and answers for the
   others are left out.
5. Cues shorter than five letters match with a real ending only. Folding makes
   "lån" and "lang" alike, and a wrong cue here decides what a word means.

Expect it to ask when a sentence uses words the caller has not listed as cues.
Ask only when something depends on the answer.

The caller stores the answers, asks the question and owns what happens next. A
reading grants nothing. A hard stop for passwords and codes belongs before this
step, in the caller.

## Where the numbers come from

The defaults were chosen by simulation over six usage patterns with real text
evidence (HAVEN purpose-driven development task
`PDD_perspective-i-butler-tolkning_2026-12-06`, note T7). They are policy
values, not constants in the algorithm: pass another policy to change them.
They have not yet been confirmed on real usage.

## Tests

`TextSignalMatcherTests`, `SignalMatchRankerTests`,
`FulfilledPurposeWeightingTests`, `WordSenseResolverTests` in `Tests/CellBaseTests`.
