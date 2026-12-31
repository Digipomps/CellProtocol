# EntityAnchor side-file encryption

Apple and Vapor use the same `EntityAnchorPersistence` codec for
`keypathstorage.json` and `entity-authority-journal.json`. The Agreement's
lifecycle policy determines encryption, defaulting to required when absent or
invalid, as for resolver snapshots. Required encryption fails if no master key
is available. There is no automatic plaintext fallback.

Ciphertext is bound to the Cell UUID, filename and owner. Files cannot be moved
between Cells or substituted between journal and snapshot. Atomic file writes
retain the existing journal-before-snapshot commit order, signature verification
and replay behavior. This remains a local authority commit, not quorum or
distributed durability.

On successful loading, valid legacy plaintext files are atomically encrypted
after their Entity/journal content and authority receipts have been validated.
An invalid file or failed decryption is retained and blocks subsequent writes.
A partial migration remains readable on restart. This does not erase old disk
blocks, snapshots or backups; their retention remains a host responsibility.

Hosts must configure the existing scoped secret provider or persistence master
key before constructing EntityAnchor directly. Resolver creation now restores
the key before invoking the Cell initializer. Existing test hosts explicitly
provide synthetic keys. No real personal files are used by regression tests.

Legacy readers cannot read these encrypted side files. Upgrade readers together
with writers; keep the durable master key available across restarts. An explicit
`ColdStorageCondition(encryptedAtRestRequired: false)` still permits plaintext;
this is trusted host policy, not an implicit downgrade when encryption fails.

## Owner-private root `memory`

Last verified against code: 2026-12-25.

`memory` holds what the owner has told an assistant, for example where the owner
is now. It is its own root (`EntityTemplateRoots.ownerPrivateRoots`) because an
Agreement on `person` reads everything below `person`. The root is not in
`agreementTemplate`. The owner reads it with `get`; another identity needs an
Agreement that names `memory`.

It is written only with batchPersist without a signed commit. Direct `set` and a
direct flow write are refused, because both publish the value on the flow. A
signed commit is refused, because the authority journal keeps every committed
value. The change trace records keypaths, purpose and model, never the value, so
keypaths below `memory` must not contain owner data. Backups and old disk blocks
remain a host responsibility, as above.

## Owner-private root `participants`

Last verified against code: 2026-12-30. `testParticipantsRootIsOwnerOnlyAndForgetsADeletedAddress`
and the rest of `EntityAnchorOwnerPrivateRootTests` (4/4) passed locally on f40a952
and again on the rebased head 2a7a312 (main 83551d4), 2026-12-31, together with the other
CellBase EntityAnchor classes. The Vapor EntityAnchor classes live in another test bundle and were not run.
CellScaffold's register tests (4/4, 9/9, real anchor 2/2) passed against 2a7a312.

`participants` holds the owner's participant register: name, e-mail, role and
group for each person the owner imported from a spreadsheet. The rules are the
same as for `memory`. E-mail must be deletable, so it does not go through the
signed journal behind `relations.validatedContacts`. Keys below the root are
hashed relation IDs (`participant-<digest>`), because the change trace records
keypaths. CellScaffold's participant register writes the whole root as one
mutation, so the trace shows only `participants`. Deleting a person rewrites the
root without that key.
