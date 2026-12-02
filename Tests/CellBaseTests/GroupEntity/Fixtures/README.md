# Group entity fixtures

The definition file of the fixture group, the contract files of
`GroupEntityCell` and `OrganizationVaultCell`, the approved surface
skeletons, and positive and negative contract fixtures for both cells.
Public keys and generated test identities only; no secrets and no real keys
belong here. CellBase names no group: the group in these files is a test
fixture.

- `group-definition.informasjonssystemer.json`: a group definition as a
  deploy would write it.
- `gruppe.v1.json`, `gi-rolle.v1.json`: byte-identical copies of the approved
  surface skeletons. The tests read the keypaths the surfaces call from them;
  they are not edited here. `GroupSurfaceConfigurationTests` holds what
  `GroupSurfaceConfiguration` builds for the fixture group equal to them,
  byte for byte.
- `group-surface-text.informasjonssystemer.json`: the words of the fixture
  group's owner surface, as a deploy would write them beside the definition:
  every text the approved skeletons show, by code. `owner.title` is
  `{group}`, the group's display name.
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

- `cell`: the reference label, `group` or `vault`.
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
