# Group entity fixtures

The definition file of the fixture group, the contract files of
`GroupEntityCell` and `OrganizationVaultCell`, the approved surface
skeletons, and positive and negative contract fixtures for both cells.
Public keys and generated test identities only; no secrets and no real keys
belong here. CellBase names no group: the group in these files is a test
fixture.

- `group-definition.informasjonssystemer.json`: a group definition as a
  deploy would write it. Its `messages` word every code, the sentences the
  cell says and every text the approved owner skeletons show; `owner.title`
  is `{group}`, the group's display name.
- `gruppe.v2.json`, `gi-rolle.v2.json`: the approved surface skeletons (v2,
  G1-GUI 3.12.2026, PDD `skeleton/`) with the changes Kjetil approved
  2026-12-05 («Gjør alle anbefalingene»): the journal time has a fixed
  width and one line; «Venter på godkjenning» is one card per pending
  proposal with the heading in the first (no root-scoped condition); the
  three pickers name their set key (`selectionActionKeypath`); the recipient
  field does not mention an invitation code. The PDD copies are to be
  brought level with these. The tests read the keypaths the surfaces call
  from them. `GroupSurfaceConfigurationTests` holds what
  `GroupSurfaceConfiguration` builds from the fixture definition equal to
  them, byte for byte.
- `min-rolle.v2.json`: the approved holder surface «Mine roller» (PDD
  `skeleton/min-rolle.v2.json`), with «Brukes av» shown only for a row that
  has `usedBy` (2026-12-05), and the revocation note as the one row of
  `myRole.state.revokedNotes`, so no condition reads root data. It reads the
  membership cell by the label `myRole` (`GroupSurfaceConfiguration.myRoleReference`).
  `GroupSurfaceConfiguration.make(.myRoles, for:)` builds it from the
  fixture definition, byte for byte (surface `my-roles`, codes
  `my-roles.*`).
- `group-state.genesis.json`: `state` of a group right after genesis, as its
  one founder reads it. The seal hash and the founder's uuid are
  placeholders.
- `group-entity-cell.contract.json`: what the group cell answers, to whom.
  `GroupEntityContractFixtureTests` compares the sections `cell`,
  `referenceLabel`, `agreementTemplate`, `get`, `set`, `acceptedPurposes`,
  `stateFields`, `flowTopics` and `refusalCodes` with what the running cell
  reports. The file names no group: `$groupCellName` stands for the group
  cell name of a group's definition, `$ownerContext` for its owner identity
  context and `$purposePrefix` for its purpose prefix.
- `organization-vault-cell.contract.json`: what the vault cell answers, to
  whom. `OrganizationVaultCellContractFixtureTests` compares the sections
  `cell`, `referenceLabel`, `agreementTemplate`, `get`, `set`, `stateFields`,
  `flowTopics`, `refusalCodes` and `errorCodes` with what the running cell
  reports. In the `cell` section `$vaultCellName` stands for the vault cell
  name of a group's definition and `$ownerContext` for its owner identity
  context.
- `group-membership-cell.contract.json`: what the membership cell answers,
  to whom (iteration 6, `access-in-agreement`).
  `GroupMembershipCellContractFixtureTests` compares the sections `cell`,
  `referenceLabel`, `agreementTemplate`, `get`, `set`, `acceptedPurposes`,
  `actionClasses` and `flowTopics` with what the running cell reports.
  `$membershipCellName` stands for the group cell name of a group's
  definition followed by `-membership`. The group cell's contract file is
  not changed by it.
- `group-surface.sample-configuration.json`: a CellConfiguration that binds
  the group cell with label `group` and reads three lists from `group.state`.
  It shows the label binding and is not a surface: no discovery, no menu slot.
- `contract/positive/`, `contract/negative/`: one call per file, made through
  the cell's own key as the requester the file names. Each suite runs the
  files of its own cell.

## Contract fixtures

```json
{ "cell": "group", "key": "proposal.create", "method": "set",
  "requester": "founder", "payload": { }, "expect": "accepted",
  "reasonCode": null, "given": "ready" }
```

- `cell`: the reference label, `group`, `vault` or `membership`. Each
  suite runs the files of its own cell. The membership cell's files run in
  a ready group whose policy names a moderator (`moderator`) and a member
  role; `narrowModerator` holds an Agreement with `proposals.mine` only.
- `expect`: `accepted` or `refused`. A refused call names the `reasonCode` the
  cell gives: the code of the authorization decision, of
  `GroupEntityCellError` or of `OrganizationVaultCellError`, or `denied` when
  a read answers `denied`.
- `given`: the phase the group is in when the call is made: `awaitingGenesis`,
  `ready` or `stopped`. Within a phase the files run in name order. Positive
  files are numbered because each builds on the ones before it. For the vault
  cell the calls before `ready` create the group, the last of `ready` stops it
  and the last of `stopped` resumes it. For the group cell the first founder
  signs the seal through the group cell, and the run has the second sign it
  before `ready`.
- A positive payload must fit the input schema of the key's Explore contract,
  and the answer must fit its `returns` schema.
- A negative file is named `<cell>.<kind>.<what>.json`, with at least the
  kinds `wrong-payload-shape`, `unknown-key` and `missing-grant` for each
  cell. A key that is not in the contract file may appear only under
  `unknown-key`.

Requesters (identities are generated per test):

| Name | Who | Holds |
|---|---|---|
| `founder` | first founder in the definition | the owners' whole contract on the group cell; nothing on the vault cell |
| `secondFounder` | second founder (group, positive run) | the same on the group cell |
| `narrowFounder` | second founder (group, negative run) | a group contract with `state` `r---` only |
| `cellOwner` | the group's cell identity, owner of both cells | owner proof; no contract |
| `nodeOwner` | the node owner of the host on the cells' resolver | the operator contract on the vault cell |
| `student` | a holder the group issues a role to (group) | nothing; reads `credentials.mine` |
| `stranger` | nobody | nothing |

Placeholders in a payload (a string that starts with `$`):

| Placeholder | Becomes |
|---|---|
| `$sealHash` | text: the seal hash of the definition, base64 |
| `$sealJSON` | bytes: the seal the definition derives, signed by every founder |
| `$descriptor:<name>` | object: public descriptor of `student`, `researcher`, `supervisor` or `newOwner` |
| `$descriptorData:<name>` | bytes: public descriptor of a requester or of `student`, `supervisor`, as JSON |
| `$proposalID` | text: the id of the group cell's last proposal |
| `$approvalJSON:approve`, `$approvalJSON:reject` | bytes: the requester's signed decision on that proposal, with fresh authentication over a nonce asked for through `proposal.challenge` |
| `$credentialID` | text: the id of the first credential in the vault's ledger |
| `$bundleJSON`, `$payloadJSON` | bytes: the vault cell's last proposal approved by `founder`, and its payload |
| `$data:<text>` | bytes: the text as UTF-8 |
