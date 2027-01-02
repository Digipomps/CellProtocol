# Cell origin proof

Status: implemented in CellBase, off by default. No cell in the product signs yet.
Purpose: `purpose://candidate.signert-opprinnelse` (PDD_signert-opprinnelse_2027-01-02, G1 and G2 approved by Kjetil 2027-01-02).
Last verified against code: 2027-01-02.

A receiver can tell which cell an element came from, and whether the cell's owner is someone the receiver knows. Two separate mechanisms:

| Who signs | What | How often |
|---|---|---|
| The cell, with its own `CellSigningKey` | `CellOriginProof` on each `FlowElement` | every element |
| The owner's identity | `CellOwnershipStatement`: this key belongs to this cell, and I own it | once per cell key |

## Turning it on

1. The runtime calls `enableOriginSigning(keyStore:requester:)` while installing the cell. `FileCellKeyStore` keeps one encrypted file per cell and refuses to write without a persistence master key.
2. The owner signs `ownershipStatementDraft()` and the cell takes it through `acceptOwnershipStatement(_:)`. Only the stored owner, with the stored key, is accepted. `BridgeIdentityVault` refuses to sign it: an owner on their own device signs there, on purpose, never as a side effect of login.
3. Flow sent through `makeCellOwnedFlowEmitterForRuntimeBinding` is then signed. `pushFlowElement` is not, because others with feed access use it.

Until the owner has vouched, elements are signed but show as unconfirmed.

## What is hashed

`FlowElementOriginHash`: SHA-256 over the RFC 8785 (JCS) form of `{"element": <the element's JSON>, "format": "haven.flow-element.v1"}`, without `hops` and `originProof`. The signer checks that the element survives an encode and decode, and sends it unsigned if not (a top-level number, list or string without a content type, and integers above 2^53).

The JSON is that of the process-wide `objectWireFormat`. Peers must already agree on it to exchange flow.

`FlowHasher.payloadHash` and `FlowEnvelope` are unchanged and unrelated.

## Forwarding

An unchanged element keeps its proof through other cells. If a feed intercept changes it, the changing cell becomes the origin. A cell that receives a tampered element passes it on as it came, so the receiver still sees the mismatch.

## Receiving

`CellOriginVerifier.verify` answers `confirmed`, `unknownOwner`, `unconfirmed` or `mismatch`. `confirmed` requires that the owner's key is on one of the receiver's own entities. A key that only came with the message is not enough. Pass `expectedOwnerKeyFingerprint` when the receiver already ties the cell to an owner.

## Limits

- It grants no rights and does not show that the owner has read the content.
- Whoever runs the scaffold holds the cell's key and can sign as its cells.
- `signedAt` is the cell's own claim. Replaying an old element gives the same id, so receivers must handle duplicates as before.
- An unsigned element can still name any cell in `origin`. It is shown as unconfirmed.
- Revocations are checked when the receiver has them. How they are distributed is not decided.
