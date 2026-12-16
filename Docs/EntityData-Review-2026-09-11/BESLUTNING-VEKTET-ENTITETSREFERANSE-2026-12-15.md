# Beslutning 15.12.2026: relasjonens referanse til entiteten er en Weighted

Kjetil besluttet dette 15.12.2026. Det er ført inn i målskjemaet. Det er ikke implementert i Swift.

## Hva som var feil

Beslutningen fra 18.11 og skjemaets `deferredDecisions` omtalte «relasjonsspesifikke kanter og
vekter» som en kontrakt som ikke var skrevet. Det var misvisende. Mekanismen finnes og er
besluttet: 22.09 slo fast at relasjoner er vektet og bærer perspektivgrafen, og vekten kommer
fra `Weighted`.

## Mekanismen, slik den står i koden

`Sources/CellBase/PurposeAndInterest`:

- `Weighted` (`Protocols.swift`) er kanten i perspektivgrafen. Den har `weight`, og enten
  `value` (noden innebygd) eller `reference` (en peker til noden).
- `Weight<T>` (`Weight.swift`) er implementasjonen for `Interest`, `Purpose` og
  `EntityRepresentation`.
- Hver `PerspectiveNode` har lister av `Weighted`, blant dem `entities`.
- `Weight.encode` skriver bare `reference` og `weight` når noden allerede står i registeret.
  Referanseformen er altså i bruk i dag.

Vekten bor på kanten, ikke i representasjonen. Da representasjonen flyttet til registeret
`entities` (18.11), mistet vekten derfor ikke plassen sin.

## Beslutningen

`relations.records.<rel>.subject.entityRef` er en `Weighted` i referanseform:

```json
"entityRef": { "weight": 0.5, "reference": "<entity-uuid i entities>" }
```

- `weight` og `reference` er påkrevd.
- Innebygd `value` avvises, fordi ingen EntityRepresentation ligger under en relasjon (21.11).
- Den rene uuid-strengen fra 18.11 avvises.
- `proofs.credentials.<id>.supports.entityRef` er ikke en kant og er fortsatt en ren uuid.

## Fortsatt åpent

- `Weight.reference` slås i dag opp på nodens `reference` i Perspective. At nøkkelen er
  entitets-uuid i `entities`, er ikke kontraktfestet.
- Rollen til `subject.perspectiveRef` er ikke beskrevet.
- Vektens verdiområde er ikke fastsatt. Skjemaet godtar et hvilket som helst tall, som Swift.
- `EntityRelationRecordV1.subject.entityRef` er fortsatt en valgfri streng i Swift.

## Bygg og kontroll

```bash
python -B apply_decisions_2026_12_15_weighted_entity_ref.py
python -B validate_decisions_2026_12_15_weighted_entity_ref.py
```

Resultatet står i [TARGET-VALIDATION-2026-12-15-WEIGHTED-ENTITY-REF.json](TARGET-VALIDATION-2026-12-15-WEIGHTED-ENTITY-REF.json):
38 kontroller, og suitene fra 22.09 til omtaler og agenda (15.12) går grønt på sine egne mål.
Kontrollen sjekker også at Swift-kilden fortsatt erklærer `Weighted` slik det er beskrevet her.
