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
with any fetch that returns the group cell's `status.list` answer as a
`GroupStatusListAnswer`: `GroupStatusListAnswer(value)` reads it from the
answer's `ValueType`, and `GroupStatusListAnswer.Field` names the fields
(`statusListJSON`, `freshnessJSON`, ...) for a transport of your own.

The mirror installs a list only when it names exactly the trusted issuer DID
and anchor, is signed by that DID, and comes with the group's signed
statement that it is the group's current list (`GroupStatusFreshness`: same
DID, anchor, sequence and payload hash, dated no more than 600 s ago and not
ahead of the node's clock by more than 300 s). The node's high-water marks are loaded
from the mark store before the first list, and a raised mark is stored before
the list that raised it is served, so an older list is refused after a
restart. When the mirror cannot refresh, it installs nothing and the
registry's age rule turns the group's credentials `unknown` after 600 s.
`health()` reports `.fresh(sequence:age:)` or `.unknown(failure)`.

Freshness means "the group itself said, at most 600 s ago, that this was its
current list": the mirror's age is counted from the instant in the group's
statement, not from when the bytes arrived. The vault signs a new statement
at most once a minute when the list is read, and at once for a new list.
Whoever answers the fetch (a bridge, a cache, another host at that endpoint)
can only hand on what the group signed; replaying an old answer keeps the
mirror fresh until 600 s after the group signed it, then the group's
credentials read `unknown` (the refresh fails with `.stale`).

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
completely: the status lookup and the write run as one step, under the
registry's fence, so no list can be accepted between them. The write runs in
the caller's own isolation, so an actor or a cell can change its own state
in it:

```swift
actor HouseStaff {
    var staff: Set<String> = []

    func add(_ id: String, credential: VCClaim, requester: Identity,
             requirement: GroupRoleRequirement) async throws -> Int? {
        try await GroupCredentialStatusCheck.performIfValid(
            credential, presentedBy: requester, requirement: requirement
        ) { status in
            self.staff.insert(id)    // on this actor; keep it short, never await
            return status.sequence
        }
    }
}
```

It throws `GroupCredentialNotValid` (with the status) when the credential is
not valid; the write did not run. A list that arrives while the write runs
waits for it, and is in force for the next check.

### Inside an Agreement condition

`GroupRoleCondition` is the condition an Agreement template carries. It
holds the trusted anchor, issuer DID, role and optional credential type, and
the keypath under the requester's own identity where the presented
credential is read:

```swift
let condition = GroupRoleCondition(
    name: "house.staff", anchor: group.anchor, issuerDID: group.issuerDID,
    role: "staff", credentialType: groupCredentialType,
    credentialKeypath: "identity.credentials.house_staff")
try template.addCondition(condition)
```

It runs the same check with the context's identity as the requester, and is
`.met` only when the answer is `valid`; `status(context:)` gives the reason.
Unlike `ProvedClaimCondition`, it compares the mirrored list's anchor with
the trusted one and needs no TrustedIssuers policy. A template with
`.automaticWhenConditionsMet` admits on it. It is encoded in the Agreement
as condition type `groupRole`.

An admission holds for as long as the contract runs; the re-check right
before the write is still needed.

For a value the consumer already holds, `check(_ presented: ValueType?, in:
ConnectContext, requirement:)` takes the requester from the context and the
presented value (`verifiableCredential`, a credential object, or JSON bytes).
`status.conditionState` is `.met` only when valid.

## 4. What a stranger learns

`status.list` is open, as the design has it: the signed list names no one,
but whether the group is ready is public there (a ready group has a list),
and so is the number of revocations by sequence and opaque ids.
`credentials.mine` gives a stranger who holds nothing one answer in every
phase, so it tells nothing beyond that.
