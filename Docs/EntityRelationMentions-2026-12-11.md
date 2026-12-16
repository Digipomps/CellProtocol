# Mentions in chats: `mention.observed`, `chat-mention`, `sourceChronicleRef`

Last verified against code: 2026-12-11 (`Sources/CellBase/PersistingCells/EntityRelationRecordV1.swift`).
Source: PDD `fang-ideer-og-personer` (CellProtocolDocuments/Deliverables/PDD_fang-ideer-og-personer_2026-12-10), WP1, G2 2026-12-11.

When the owner, or an agent working for the owner, names a person in a chat (a Claude project, a Codex session, Butler),
the owner's entity records it as a relation, and the message as a reference.

- `EntityRelationOriginKind.chatMention` (`"chat-mention"`): the relation entered the entity because the person was named in a chat. It is inferred, not declared by the person; `standing.trust` stays `none`.
- `EntityRelationInteractionKind.mentionObserved` (`"mention.observed"`): one mention, one event at `chronicle[id=relation-event-<relationID>-<eventID>]`. It has no channel and changes neither channels nor trust; it is counted in `interactions` (count, `byKind["mention.observed"]`, `lastAt`, `lastChronicleRef`).
- `EntityRelationInteractionEvent.sourceChronicleRef` (optional): the id of an ordinary chronicle entry, `chronicle[id=<ref>]`, that stands for the source message. The same message gives the same id, so one message is one entry however many people it names. The ref must be a valid identifier and must not start with `relation-event-`. The message text is never stored; under the default `metadata` policy `summary` is dropped as before.
- Events without the field encode exactly as before, so stored events still compare equal on replay.

Writes still go only through the owner-proven batch (`haven.entity-relation-batch.v1`). Nothing here lets anyone but the owner write.

Target schemas: the three additions are applied by the build step
`Docs/EntityData-Review-2026-09-11/apply_decisions_2026_12_15_mentions_agenda.py`. The schema files are
generated, so edit the step, not the files (a rebuild on 2026-12-15 dropped the hand-written entries).
