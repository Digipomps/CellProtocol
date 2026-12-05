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
  on the group directory. A host need not derive the DID:
  `GroupDefinition.issuerDID()` gives it from the definition alone, and
  `GroupRegistrationReport.Group.issuerDID` names it for every group a start
  registered and did not refuse;
- the role the operation needs, as the group's role id (see section 5), and
  optionally the group's credential type;
- for an Agreement condition, the TrustedIssuers context the node owner
  lists the group for.

```swift
let group = GroupTrustedIssuer(anchor: try GroupAnchor(validating: anchorID), issuerDID: issuerDID)
// The role id from the group's role catalogue, never its label.
let staffRoleID = "k4m9q2x7w1ab"
let requirement = GroupRoleRequirement(
    anchor: group.anchor, issuerDID: group.issuerDID, role: staffRoleID, credentialType: groupCredentialType)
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
| `unknown` | no mirrored list for the issuer, or older than 600 s (see "Unknown status" below) |
| `revoked` | the mirrored list revokes it |
| `notTrustedByNode` | only from `GroupRoleCondition` (`status` and `performIfValid`): the node owner's TrustedIssuers does not trust the issuer for the condition's context |

### Unknown status, and no call to the group

The check reads only the node's `CredentialStatusRegistry`. It is given the
credential, the anchor, the issuer's DID and the registry, and no cell, so
the only way to the group is the mirror's own fetch, on its own timer.
`GroupStatusMirrorTests.testARoleCheckMakesNoCallToTheGroup` shows the
decisions do not need the group: after one refresh, the group cell and the
vault cell are taken off the node's resolver, and the process resolver is
one with no cells. Then 50 checks on the fresh mirror are `valid`, 50 checks
on the stale mirror are `unknown`, and the mirror's fetch count stays at 1.

When the mirror is older than the window, or the node has never had a list,
the decision is `unknown`. It is its own decision: never `revoked`, never a
missing role. Through an Agreement condition the same case reaches
TrustedIssuers as the reason `revocation_status_unknown`
(`fixtures/interop/v1/org.access-matrix.json`, scenario `status-unknown`).
A service with its own refusal codes maps `unknown` to its own code. The
student quota service is specified to answer `role_status_unknown`
(CellProtocolDocuments, `Deliverables/PDD_informasjonssystemer-gruppeentitet_2026-11-17/FORMAALSSPEC.md`,
test `test.ge.status-offline`, from the Mistral quota PDD); that service is
not built yet. CellBase does not have a code by that name.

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
holds the trusted anchor, issuer DID, role and optional credential type, the
keypath under the requester's own identity where the presented credential
is read, and the TrustedIssuers context the node owner lists the group for:

```swift
let condition = GroupRoleCondition(
    name: "house.staff", anchor: group.anchor, issuerDID: group.issuerDID,
    role: staffRoleID, credentialType: groupCredentialType,
    credentialKeypath: "identity.credentials.house_staff",
    trustContextID: "house.staff")
try template.addCondition(condition)
```

It is `.met` only when both of these pass; `status(context:)` gives the
reason:

1. the same check as above, with the context's identity as the requester
   (which also compares the mirrored list's anchor with the trusted one);
2. the node's trust: the TrustedIssuers of the node whose resolver hosts the
   target cell (`cell:///TrustedIssuers`) evaluates the presented credential
   for `trustContextID` and answers `trusted`. Only a TrustedIssuers the node
   owner owns counts: the owner the resolver's group host names, the one
   `trust.list` writes for. That holds only while the node owner lists the
   group's issuer for that context with `trust.list`, under the policy
   `trust.list` wrote (credential type, claim path, expected value,
   revocation check).

The consumer's configuration alone therefore trusts nothing: an unlisted
group, a group listed only for another context, and a group the node owner
delisted are refused with `notTrustedByNode`, and so is every evaluation
when the target cell has no hosting resolver, that resolver has no group
host or no TrustedIssuers, or its TrustedIssuers is owned by anyone but the
node owner, the consumer included (fail closed). The role the condition names must be the one
the context's policy expects.

A template with `.automaticWhenConditionsMet` admits on it only when the
condition is checkable: `fault` is nil, that is, an anchor, a did:key issuer,
a role, a keypath under `identity.` and a non-empty trust context. It is
encoded in the Agreement as condition type `groupRole`; an Agreement whose
`groupRole` condition carries no `trustContextID` does not decode. The
interop fixtures `group.role-condition.*` hold a template that carries one,
and the faults by code.

The design listed "no new Agreement condition type" as a non-goal. This one
is kept because it is the per-operation check consumers need, and it adds no
trust of its own: it admits only a credential the node's TrustedIssuers
trusts for the context, and on top of that refuses one whose mirrored list
is another group's.

An admission holds for as long as the contract runs. A write that relies
on it re-checks right before the write with the condition's own
`performIfValid`, which makes both checks again, so a revocation and a
delisting by the node owner both stop the write:

```swift
// In the consumer cell's write intercept; `requester` is the caller the
// intercept was handed, `credential` the one they present.
try await condition.performIfValid(credential, presentedBy: requester, at: self) { _ in
    try applyStaffChange(payload)    // synchronous; runs inside the registry's fence
}
```

It throws `GroupCredentialNotValid` with `notTrustedByNode` once the node
owner has delisted the group for the context. The node's trust is asked
before the fence, as its own `await`; the group's status check and the write
then run under the fence as in `GroupCredentialStatusCheck.performIfValid`.
`GroupCredentialStatusCheck.performIfValid` alone does not ask the node's
TrustedIssuers: it does not see a delisting, and is not the re-check for a
write on this condition.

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

## 5. Roles are ids (iteration 6)

- A role is an id that means nothing: exactly 12 characters from
  `[a-z0-9-]` (`GroupIdentifier`). Rule ids, `amendmentRuleID` and template
  ids follow the same rule. Python and Go check the same constant.
- What a role is called is in the group's role catalogue, per language
  (`GroupRoleCatalogue`, `labels`), which the owners govern. A consumer
  compares ids and never a label: a label never grants or refuses anything.
- `GovernancePolicy.ownerRoleID` names the role whose holders own the group;
  `memberRoleID` names the role a membership credential carries. Both are in
  the policy hash and change only with `policy.amend`. No code finds an owner
  or a member by a word.
- Moderators admit and remove members in the group's membership cell
  (`GroupMembershipCell`, keys `admit.propose`, `revoke.propose`,
  `proposal.challenge`, `proposal.approve`, `proposal.reject`,
  `proposals.mine`). Every one of those keys asks at every call whether the
  requester is a member of the policy in force who holds a role a
  `membership.*` rule names (`admission.admitted`). The group cell stays the
  owners' cell. There is no moderator surface yet.
- A holder reads its own roles in the same cell: key `state`, the `state` of
  the group cell's `credentials.mine` and nothing more, read by the holder's
  surface «Mine roller» under the label `myRole`
  (`GroupSurfaceConfiguration.make(.myRoles, for:)`, bound by
  `myRoleReference`; the revocation note is a list row, so a renderer
  without root data shows it). The template's one condition
  (`admission.agreement`) admits a moderator or a holder of a credential the
  group issued to the requester's key (the did:key of the key is the
  credential's subject; Python and Go decide the same,
  `group.membership-contract`); `state` asks again for such a credential,
  so a moderator without one reads nothing and a holder reaches no
  moderator key.
- What an approver signs over (`payloadSummary`) is a code with ids
  (`summary.role-issue`, `summary.role-revoke`, ...), never a sentence. Names
  are put in only when it is shown (`GroupLabels`, data in
  `fixtures/interop/v1/group-labels.v1.json`), in the language of the
  group's definition (`locale`); a language per approver is not built.
  When no language has a label, a neutral placeholder with a short
  fingerprint of the id is shown; an id is never shown as a name.
