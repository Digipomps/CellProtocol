# Group entity fixtures

The definition file of the fixture group, the contract file of
`OrganizationVaultCell`, and positive and negative contract fixtures for it.
Public keys and generated test identities only; no secrets and no real keys
belong here. CellBase names no group: the group in these files is a test
fixture.

- `group-definition.informasjonssystemer.json`: a group definition as a
  deploy would write it.
- `organization-vault-cell.contract.json`: what the vault cell answers, to
  whom. `OrganizationVaultCellContractFixtureTests` compares the sections
  `cell`, `referenceLabel`, `agreementTemplate`, `get`, `set`, `stateFields`,
  `flowTopics`, `refusalCodes` and `errorCodes` with what the running cell
  reports (its Explore manifest and its Agreement template). The other fields
  are prose for the reader. Keys are relative to the reference label. The
  file names no group: in the `cell` section `$vaultCellName` stands for the
  vault cell name of a group's definition and `$ownerContext` for its owner
  identity context.
- `contract/positive/`, `contract/negative/`: one call per file, made through
  the cell's own key as the requester the file names.

## Contract fixtures

```json
{ "cell": "vault", "key": "operate.stop", "method": "set",
  "requester": "nodeOwner", "payload": { }, "expect": "accepted",
  "reasonCode": null, "given": "ready" }
```

- `cell`: the reference label, `vault`.
- `expect`: `accepted` or `refused`. A refused call names the `reasonCode` the
  cell gives: the code of the authorization decision or of
  `OrganizationVaultCellError`, or `denied` when a read answers `denied`.
- `given`: the phase the group is in when the call is made: `awaitingGenesis`,
  `ready` or `stopped`. Within a phase the files run in name order. Positive
  files are numbered because each builds on the ones before it; the calls
  before `ready` create the group, the last of `ready` stops it and the last
  of `stopped` resumes it.
- A positive payload must fit the input schema of the key's Explore contract,
  and the answer must fit its `returns` schema.
- A negative file is named `<cell>.<kind>.<what>.json`, with at least the
  kinds `wrong-payload-shape`, `unknown-key` and `missing-grant`. A key that
  is not in the contract file may appear only under `unknown-key`.

Requesters (identities are generated per test):

| Name | Who | Holds |
|---|---|---|
| `founder` | first founder in the definition | nothing on the vault cell |
| `cellOwner` | the group's cell identity, owner of the cell | owner proof; no contract |
| `nodeOwner` | the node owner of the host on the cell's resolver | the operator contract |
| `stranger` | nobody | nothing |

Placeholders in a payload (a string that starts with `$`):

| Placeholder | Becomes |
|---|---|
| `$sealJSON` | bytes: the seal the definition derives, signed by every founder |
| `$descriptorData:<name>` | bytes: public descriptor of a requester or of `student`, `supervisor`, as JSON |
| `$bundleJSON`, `$payloadJSON` | bytes: the vault cell's last proposal approved by `founder`, and its payload |
| `$data:<text>` | bytes: the text as UTF-8 |
