# Agreement admission: open grants (2026-12-12)

`GeneralCell.agreementAdmissionOpenGrants` lets a cell name keypaths that a requester who is
not the owner may contract for without the owner's approval, each with the exact permission
allowed (eight-letter form, for example `"rw------"`).

- Empty by default. Cells that do not override it behave as before.
- Every requested grant must be listed with exactly that permission. One grant outside the
  list, or latent `other` bits, sends the whole request back to `agreementAdmissionPolicy`.
- The request must still be derived from the cell's agreement template, and the requester must
  still prove its signing key (`checkIdentityOrigin`).

Use it only for an entry point whose own operation proves the caller. The first user is
CellScaffold's `WorkbenchAccessGrantCell` with `acceptInvite`: an invitation is bound to one
identity UUID and signing-key fingerprint, and `acceptInvite` verifies requester control, so a
contract for `acceptInvite` alone lets an agent redeem an invitation issued to it and nothing
else (Kjetil's decision 2026-12-12, PDD fang-ideer-og-personer WP0).

Tests: `GeneralCellInterfaceTests.testOpenGrant*` and
`testCellWithoutOpenGrantsStillNeedsTheOwnerForTheSameRequest`.
