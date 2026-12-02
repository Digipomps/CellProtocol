<!--
SPDX-License-Identifier: Apache-2.0
SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
-->

# Relying on a group's roles: status mirror and per-operation check

For a cell (for example a house or staff adapter) that lets a requester do
something because a group gave them a role. Everything here is public API in
`CellBase`; nothing names a group.

## 1. Configuration the consumer holds

- the group's anchor ID (`entity:<slug>`) and its issuer DID (the did:key of
  the group's custodian key), as the node owner listed them with `trust.list`
  on the group directory;
- the role the operation needs, and optionally the group's credential type.

```swift
let group = GroupTrustedIssuer(anchor: try GroupAnchor(validating: anchorID), issuerDID: issuerDID)
let requirement = GroupRoleRequirement(
    anchor: group.anchor, issuerDID: group.issuerDID, role: "staff", credentialType: groupCredentialType)
```

Nothing is taken from the presented credential for these values.

## 2. Keep the node's status mirror fresh

On the group's own node, the vault cell feeds the process's
`CredentialStatusRegistry` at every change and on its heartbeat. On any other
node, run one `GroupStatusMirror` per trusted group:

```swift
let mirror = try host.statusMirror(of: group, from: "cell:///<group cell name>")
await mirror.start()          // fetches status.list every 120 s (a fifth of the 600 s window)
```

or, without a group host, `GroupStatusMirror(trusting:registry:markStore:fetch:)`
with any fetch that returns the `statusListJSON` bytes of the group cell's
`status.list` answer.

The mirror installs a list only when it names exactly the trusted issuer DID
and anchor and is signed by that DID. The node's high-water marks are loaded
from the mark store before the first list, and a raised mark is stored before
the list that raised it is served, so an older list is refused after a
restart. When the mirror cannot refresh, it installs nothing and the
registry's age rule turns the group's credentials `unknown` after 600 s.
`health()` reports `.fresh(sequence:age:)` or `.unknown(failure)`.

Freshness means "fetched from the group's cell recently". The list carries no
signed time, so fetch from the group's own node over an authenticated
channel.

## 3. The check

`GroupCredentialStatusCheck.check(_:presentedBy:requirement:)` answers a
`GroupCredentialStatus` with a `decision`, the `sequence` of the status list
it used, the mirror's `age` and the `credentialID`. Valid only when every one
of these holds; each failure has its own decision:

| Decision | Meaning |
|---|---|
| `notARoleCredential` | not an organization role credential, no id, or no readable `validUntil` |
| `anchorMismatch` | the credential, or the mirrored list, is for another group |
| `issuerMismatch` | another issuer than the trusted DID, or the signature does not verify under it |
| `subjectMismatch` | `credentialSubject.id` is not the requester's own did:key |
| `credentialTypeMismatch` | the required credential type is not in `type` |
| `roleMismatch` | `credentialSubject.role` is not the required role |
| `expired` | the signed `validUntil` has passed |
| `notYetValid` | issued later than now (beyond a 300 s clock allowance) |
| `unknown` | no mirrored list for the issuer, or older than 600 s |
| `revoked` | the mirrored list revokes it |

### Right before the write

A decision holds for the instant it was made. Check again as the **last
`await` before the write**, and write synchronously after it:

```swift
let status = await GroupCredentialStatusCheck.check(credential, presentedBy: requester, requirement: requirement)
guard status.isValid else { throw Refusal(status.decision) }
try applyStaffChange(payload)        // no await between the check and this line
```

A check made at admission or earlier in the call does not count: a
revocation can land on the mirror while the call awaits anything else.

Where the write itself is synchronous, `performIfValid` closes the window
completely: the status lookup and the write run as one step on the registry,
so no list can be accepted between them.

```swift
let sequence = try await GroupCredentialStatusCheck.performIfValid(
    credential, presentedBy: requester, requirement: requirement
) { status in
    try applyStaffChange(payload)    // runs on the registry; keep it short, never await
    return status.sequence
}
```

It throws `GroupCredentialNotValid` (with the status) when the credential is
not valid; the write did not run.

### Inside an Agreement condition

`check(_ presented: ValueType?, in: ConnectContext, requirement:)` takes the
requester from the context and the presented value as a condition reads it
(`verifiableCredential`, a credential object, or JSON bytes).
`status.conditionState` is `.met` only when valid. A practical form is the
one the group cell uses for its own owners: the consumer cell answers an open
probe key by running this check on the credential the requester presented to
it, and its Agreement template carries a `LookupCondition` on
`target.<probe>`, which is evaluated again at every access. The re-check
before the write is still needed.
