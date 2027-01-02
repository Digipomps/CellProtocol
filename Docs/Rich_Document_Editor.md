# Native rich document editor: when it reads and sends

The editor in `Sources/CellApple/RichDocument` shows a document cell that follows
`haven.document.v1` (`document.current`) and `haven.document.change.v1`
(`document.change`). `RichDocumentSession` in `Sources/CellBase/RichText` owns the
queue, the rebase on conflict and the draft on the device.

Nothing here runs on a fixed beat. An open document that nobody touches gives
0 reads, 0 sends and 0 armed timers.

## Reads of `document.current`

| Event | Source |
|---|---|
| The editor opens or opens again | `RichDocumentEditorModel.start` |
| A `document.change` Flow element | `PortholeViewModel.flowElements`, through `RichDocumentHostSignals.newest` |
| A bridge connection is established | `lightweightBridgeConnectionStatusDidChange` with phase `connected` |
| The app becomes active, or the Mac wakes | `RichDocumentHostSignals.wake` |

One read runs at a time. Flow elements that arrive meanwhile give one more read
in all. A connection signal during a read gives none, since that read is
answered over the new connection or arms the retry.

## Retry

Only a cell that cannot be reached is retried: after 1, 2, 4 … at most 60
seconds, until it answers. An answer ends the retry, also when the answer is a
refusal. `persistencePending` is an answer: the change stays in the draft and is
sent again on the next edit, Flow element, connection or activation.

## Presence

- The position is sent 600 ms after the cursor last moved, once no text is waiting.
- Text from others moves the cursor, but sends nothing: the cell moves the stored
  position by the same change.
- Closing the editor sends `presence` without a range, if a position was sent.
- Another writer's caret is hidden 90 seconds after its last position, with one
  wait until the next expiry.

There is no heartbeat. Whether a marked passage still counts for writing help
after 90 seconds is decided by the document cell, not by this client.

## Dependency that is not met yet

Live updates need Flow to reach Porthole for as long as the document is open.
Measured 2026-12-29 in `RichDocumentFlowOverBridgeTests`:

- While the bridge channel lives, `document.change` reaches the host.
- After the channel is replaced, a cell that subscribed earlier hears nothing and
  is not told. A cell that subscribes on the new channel does hear.

A channel lives 300 seconds. Until the bridge resumes subscriptions, an open
editor shows other people's changes only when one of the other read events above
happens. The fix belongs to the bridge; the editor has no timed fallback. Do not
release this editor before that fix.

Tests: `RichDocumentWithoutPollingTests` (steered clock), `RichDocumentSessionTests`.
