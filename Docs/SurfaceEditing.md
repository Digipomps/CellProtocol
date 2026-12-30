# CellSurfaceEditing

A separate library for surfaces whose owner edits them: drafts, approval, publication, versions and the agreement that governs them. No cell uses it yet. Nothing in `CellBase` depends on it.

- `SurfaceJournal` holds one surface as numbered entries that are only added. Restoring an old version adds a new one. There is no call that replaces or deletes an entry.
- `SurfaceAgreement` names editors and approvers, how many must approve (`one`, `another`, `all`, `atLeast`), and conditions on data. The cell's owner can always change it.
- `RetentionCondition` answers whether a record may be deleted. The host must ask before it deletes. Taking the condition out does not release records that were made while it applied.
- `ValidatedApprovalCondition` answers whether changed data may be shown as confirmed. The host does the validation.

## What the host cell must do

- Pass its own owner and a requester that is already authenticated. The library does not authenticate and never stores or changes who owns the cell.
- Use a `surfaceID` that contains the cell's UUID. The file helpers name a cell's directory after the cell's name, so cells of the same name can share it.
- Encode and decode the CellConfiguration, and validate it in the closure.
- Read an existing stored surface in with `importExisting` and leave the old file in place. If it cannot be read, stop and report it.
- On `unreadable`, show the error. Do not fall back to a standard surface and save on top of it.
- Emit its own Flow event after a change. The library does not watch files.

## Limits

- A missing or altered entry is detected by the hash chain. Entries missing from the end, or a chain rewritten by someone with file access, are not. Entries are not signed.
- Tested on macOS only so far.
