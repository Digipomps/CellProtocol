# Semantic context producer cells

Purpose: `purpose://personal-context.semantic-state`. HD-0584 extends the context-event contract with explicit place/presence and scheduled time labels. Source candidate only: Swift typechecking, XCTest, current-main integration and native/web acceptance remain pending.

## Entry points

Native `AppInitializer` registers `PlaceContext`, `SocialPresenceContext` and `TimeRhythmContext` as private identity-unique persistent cells. All three implementations live in CellBase; a server host can register these exact types through `CellResolver.addCellResolve`, with `.identityUnique`, `.persistant`, `identityDomain: "private"`. The server bootstrap is **not yet changed**; coordinate it with HD-0569/WP1. Its current 755914f candidate does not yet contain `PerspectiveContext.swift` or `ContextSchemas.swift`; this branch retains the prerequisite 9171dcf contract.

The host must set `CellBase.documentRootPath` first. Binding and the native initializer already set it in the inspected baseline. Producer data is new, per UUID under `<documentRoot>/ContextProducers/<uuid>.json`; existing Perspective storage is not moved. Each UUID is owned by one live resolver instance. Cell encoding preserves the UUID/owner; on decode, bind the stored owner to the real runtime identity before access. Corrupt state fails closed. A live/encoded committed revision also prevents a missing or older record from being silently treated as new. No permission grants are installed by these producers.

For place and presence, SET `context.select` with:

```json
{"labels":["home"],"validUntil":"2026-12-08T12:00:00Z"}
```

Use a future expiry, at most seven days. Place accepts one label. Presence accepts up to 16 unique labels, e.g. `physical:family` and `digital:colleagues`. Empty labels explicitly clear to **unknown**, not “alone”. Relationships/membership are separate and never inferred. Repeating the same selection/expiry does not increment the revision or emit again. Extending expiry is a new observation.

For time rhythm, SET `context.configure`:

```json
{"enabled":true,"timeZone":"Europe/Oslo","windows":[
 {"label":"breakfast-time","weekdays":[2,3,4,5,6],"startMinute":420,"endMinute":480},
 {"label":"lunch-time","weekdays":[2,3,4,5,6],"startMinute":720,"endMinute":780}
]}
```

Weekdays follow Gregorian Calendar (Sunday=1). Windows are half-open; overnight windows belong to the start weekday. `endMinute:1440` means next midnight. Nonexistent DST wall times advance to the next valid time; repeated wall times use the first occurrence. Overlapping labels are sorted and deduplicated. An enabled empty schedule is **known empty**, with evidence renewed daily. Disabled/unconfigured context is unknown. Labels are time windows, never proof of eating or attending an activity.

GET `context` returns `kind`, `observation`, `selection` and `rhythm`; GET `context.observation` is the existing Perspective snapshot contract. Every operation requires proof of ownership, including when generic runtime debug admission is enabled. Non-owner access remains denied.

## Flow, storage and time

The source emits `context.observation.changed` with a `ContextObservation` payload. It persists and reads back the candidate before changing live state, publishing Flow or returning `ok`. Before later mutation/read it rereads the same durable UUID, including after an uncertain write. The cell does not claim event delivery is durable; a consumer reconnects with its snapshot.

One cancellable task waits for the next time boundary or manual expiry; no repeated polling. Read/access also recomputes against wall-clock time. There is no independent system-clock-change observer: a clock jump is reflected on the next access or scheduled wake. At expiry the source emits an expired observation (empty labels, `left`), so the existing Perspective state marks the source unknown. It never renews manual evidence merely because the process restarted. File failures produce errors, not a successful empty state; consumers must continue to honor `validUntil`.

## Perspective binding and acceptance

Add source entries to the owner's existing `perspective.context.configure` configuration **without replacing other sources/rules**, e.g. sourceID `place`, endpoint `cell:///PlaceContext`, snapshotKey `context.observation`, enabled true. Rules use the existing `contains-label` predicate. Time and presence use separate source IDs. This document does not apply user configuration or access protected workbenches.

Authored verification: `ContextProducerTests` (9 deterministic cases) and `ContextProducerCellTests` (8 contract/runtime cases), including a producer→Perspective Flow test with debug authorization bypass disabled. Execute through the approved Deploy window; no test pass is claimed here. Runtime acceptance requires the real installed producer version, normal authenticated resolver entry, visible Perspective change, expiry and same-ID read after restart in native and web. Unit tests and native registration are not web installation evidence.
