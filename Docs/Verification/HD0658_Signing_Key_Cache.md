# HD-0658 — signing-key lookup and named owner refresh

Source candidate on top of the HD-0527 combined line. This document describes
the change, not an installed or runtime-accepted release.

## Invariants

- Each IdentityVault actor retains successful SecKey references and their public
  bytes. Private representations are never added to this cache. Missing items
  and errors are retried, not retained as successful or permanent negative results.
- The real reader still uses SecItemCopyMatching with the existing LAContext.
  Signatures still use SecKeyCreateSignature and existing key access controls.
  A reference cache is not an authentication cache or a signing authorization.
- Context replacement clears references and successful health checks. Every
  explicit default-vault assignment increments CellBase.identityVaultGeneration;
  a vault checks this before cache use, including a switch away and back.
- In-process tagged key creation/import brackets its mutation with per-tag
  revisions. An in-progress or changed revision rejects cache publication.
  Health metadata is accepted only when the same revision spans reconciliation
  and material verification. Identity updates invalidate that identity's health
  check. Signing rejects a key whose public bytes differ from stored metadata.
- Authentication/cancellation errors return an unavailable identity and an
  identity diagnostic. They do not regenerate a key or remove the prior identity
  during a failed rebind. Migration keeps the prior record on signing-read error.
- Named owner refresh looks up each domain once, joins simultaneous requests,
  and retries failures. The `IfNeeded` entry repeats only for a changed vault or
  registration revision, or after failure. Explicit refresh remains available.
  A late old-vault result cannot publish owners under a new vault generation;
  the waiting caller follows the replacement generation before returning.

## Boundaries

The production tagged-key mutations found for this change are v2/v4 creation
and private-key import in IdentityVault.swift. SecKeyStore uses application
labels, and the other inspected CellApple deletion APIs target generic passwords.
External keychain administration is not observable through those hooks:
call `IdentityVault.invalidateSigningKeyCache()` after an external change, or
start a new vault session/process. No immediate external-revocation guarantee is
claimed. Actual retained-handle deletion behavior and user-presence enforcement
must be checked in the signed app before installed acceptance.

This change does not remove existing privateKeyData/legacy export APIs, alter
the wire format, relax grants, or change how keys are protected at creation.

## Evidence required

AppleSigningKeyCacheTests uses nonpersistent SecKey fixtures and a memory-only
vault seam; it does not read the owner's vault. NamedResolveOwnerRefreshTests
uses real resolver descriptors with a counting vault and held async reads.
Execute both suites and AppleIdentityVaultKeyStorageTests through the Deploy
window, then the existing HD-0527 bridge regressions and Binding tests.

Source syntax parsing is separate from type checking and executed tests. Keep
their results distinct in the HD-0658 qualification receipt.

The installed acceptance must first obtain authenticated cell responses through
the same bridge and identity as the failed surface. Then measure catalog and
entity-extension click-to-content and observe active/idle connection breaks,
separately from planned renewals. Record actual application provenance. The
historical 5,177 keychain lookups in six minutes is the 9 December baseline,
not a new measurement. Unique key/domain/cell counts remain unmeasured until the
aggregate inventory/cache/refresh diagnostics run in the actual app.
