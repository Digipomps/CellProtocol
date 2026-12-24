# FeedbackInboxCell

Last verified against code 2026-12-22 (source review only).

Each instance has its own owner, UUID, agreement, sequence and persisted messages.
Register `FeedbackInboxCell.self` as `FeedbackInboxCell` with the host's
`CellResolver.tcUtility` and configure that resolver as the default. Writes
require a matching revision read back from typed storage before acknowledgement.
After restore, bind the signing owner for new admissions.

| Key | Access | Effect |
| --- | --- | --- |
| `feedback.submit` | `-w--` | Accept `clientId`, `kind` (bug or wish), nonblank `text`, `context` rows with key, label and value, optional `purposeTree.nodes` with id, name, optional parentId and ref, and optional `attachments` (reference strings). |
| `feedback.mine` | `r---` | List the sender's submissions with receipt fields, status and nullable reply. |
| `feedback.pending` | owner read | List untaken messages with sender UUID and signing key fingerprint. |
| `feedback.take` | owner write | Associate `id` with `externalRef` and remove it from pending. |
| `feedback.setStatus` | owner write | Set `id` to status received, inProgress, resolved or notRelevant. |
| `feedback.reply` | owner write | Set the reply for `id` to `text`. |

The receipt contains `status: "ok"`, `id`, `number` and `receivedAt` (Unix milliseconds).
Retries with the same signing identity and clientId return the original receipt,
including after take. An owner subscribing through `flow(requester:)` receives
topic `feedback` with the operation title and message ID on insertion, status
change or reply change. The sender template grants no feed or owner operations.

## Sender agreement

Use the public template with `addAgreement(_:for:)` for the signed-in requester.
Local `LoginCondition` requires live proof of the signing key. The host must
bind this identity to its authenticated session. The cell cannot verify a web
session or an external login endpoint. A public identity descriptor is insufficient.
The owner can replace the template's `conditions` in configuration, for example
with a `LookupCondition` backed by a trusted group membership source. Restoring
the cell preserves the selection. Existing contracts must still match it.

A condition needs a wire type in both `Agreement` and `TypedCondition` because
signing takes a Codable snapshot. On 51d2f088 the login stub always returned
unresolved and lacked a wire type. Check a template round trip, signed admission,
a proofless caller and restoration of a signed contract for every new condition.
