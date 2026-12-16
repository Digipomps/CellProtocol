# EntityData v2 — løpende målmodell

Oppdatert med entitetsregisteret fra 18.11.2026, konferansebeslutningen fra 21.11.2026 og agenda-beslutningen fra 15.12.2026. Målskjemaet er én fil som utvikler seg. Beslutningene fra
[22.09 og avklaringen 23.09](BESLUTNING-UUID-OG-GRUPPER-2026-09-22.md#løst-23092026-følg-entityrepresentation-mønsteret)
er lagt etter [16.09-gjennomgangen](GJENNOMGANG_KJETIL_2026-09-16.md).
Undergruppesteget fra 23.09 følger deretter; det innfører `partOf` og tar ut
`relations.bokprosjekt` fra målskjemaet. Deretter fjerner 25.09-steget `person.skills`: skills er bare formål.
18.11-steget samler alle entiteter i registeret `entities`. 21.11-steget legger inn konferansen som egen entitet. 15.12-steget fører omtalefeltene fra 11.12 inn i kjeden og flytter valgte sesjoner til `agenda.choices`. Åpne detaljer er fortsatt åpne.
Dette er dokumentasjon og målstruktur; ingen Swift-implementasjon eller migrering er utført.

| Fil | Rolle |
|---|---|
| [EntityData.v2.schema.json](EntityData.v2.schema.json) | Det ene gjeldende målskjemaet. |
| [EntityData.v2.example.json](EntityData.v2.example.json) | Fiktivt eksempel i målformen. |
| [EntityRepresentation.v2.schema.json](EntityRepresentation.v2.schema.json) | Grafutsnitt med identiske delte definisjoner fra målskjemaet. |
| [current-review.json](current-review.json) | Peker til gjeldende filer, beslutningskilder og byggekommando. |
| [EntityData.review.schema.json](EntityData.review.schema.json) | Urørt runtime-grunnlag; beskriver den undersøkte lagringsformen i koden. |

Filnavn og eksisterende `$id` er beholdt. Datoen i `$id` er opprinnelse;
`x-haven.decisionsAsOf` og `current-review.json` angir innarbeidet beslutningsdato.
Ingen ny datamodellversjon eller wire-eksponeringskontrakt er vedtatt her.

## Beslutningene 22.09 i målskjemaet

- `groups.<group-uuid>` har påkrevd `name` og `members`, samt valgfri `partOf`
  med foreldregruppens uuid. En rotgruppe har ingen forelder. Barnet peker oppover;
  barnelisten persisteres ikke, men bygges ved dekoding som alle andre bakveier.
  Gruppeobjektet tillater bare disse tre feltene. `members` er en flat, uvektet
  liste med bare entitets-uuid-er til `relations.entities`. Gruppe-uuid-er i
  `members` skal avvises. Som de andre røttene er `groups` valgfri.
- `relations` beholder ni reserverte nøkler, inkludert `validatedContacts`.
  `relations.bokprosjekt` er tatt ut og erstattet av `groups`-roten.
  Den gamle formen og eierdefinerte navngitte lister avvises med
  `additionalProperties: false`.
- `relations.entities`, `relations.identities`, `relations.records` og `groups`
  krever UUID-nøkler gjennom `propertyNames.pattern`. 23.09-steget håndhever nå
  også kravet for `records`, med `maxLength: 36`. Det fiktive eksempelets
  `relation-demo` blir fast UUID `40000000-0000-4000-8000-000000000001`.
  Kontaktpostens nøkkel, begge `relationID`-felt, kontaktstien og den fiktive
  celleadressen omskrives sammen. Validatorfixturen bruker i tillegg
  `40000000-0000-4000-8000-000000000002` for `rellea` og kontrollerer omskriving
  av både `supports.keypaths` og `proofs.index.byKeypath`. Ukjente forekomster,
  kollisjoner og uoppløselige lokale stier stopper transformasjonen.
- `relations.identities.*.entityRefs` og `relations.entities.*.relationRefs`
  er fjernet og eksplisitt forbudt, også når postene ellers er åpne objekter.
  `relations.entities.*.identityRefs` og `relations.records.*.subject.entityRef`
  beholdes. Beskrivelsene sier at motsatt retning bygges ved dekoding, i minnet.
- Eksempelet beholder de to entitetene og gruppene Venner og Samarbeidspartnere. I tillegg
  har det tre nivåer med fiktive navn: prosjektet «Bokverkstedet ved Månesjøen»,
  kapittelet «Broer mellom ideer», og to arbeidsgrupper under samme kapittel.
  Prosjekt-uuid ender på `0003`, kapittelet på `0004`, arbeidsgruppene på `0005`
  og `0006`. Entitetene er medlemmer i hver sin arbeidsgruppe. Alle referanser
  kontrolleres mot eksempelets kart; UUID-prefiksene er ingen typekontrakt.

JSON Schema kontrollerer UUID-syntaks, ikke om en UUID finnes i et annet kart.
Dokumentasjonsvalidatoren kjører derfor en separat kontroll som avviser gruppe-
og relasjons-uuid-er i `members`, ukjente entiteter og ugyldige gruppeforeldre.
JSON Schema kan heller ikke fange sykler i `partOf`; dekoderen må avvise sykler,
inkludert selvreferanser. Negative prøver viser at skjemaet alene slipper gjennom
disse semantiske feilene, mens referansekontrollen avviser dem. Dette er Python-
kontroller av komplette lokale kart, ingen implementert Swift-dekoder.
Se [Draft 2020-12, strukturell validering](https://json-schema.org/draft/2020-12/json-schema-validation#section-3)
for skillet mellom skjemakontroll og dokumentets øvrige semantikk.

## Bevismønsteret 23.09 i målskjemaet

`proofs.credentials` er det ene persisterte, flate lageret for bevispostene,
nøklet på bevis-uuid med samme `propertyNames.pattern` som de øvrige UUID-kartene.
Posten har de seks feltene etterspurt fra `VCClaim`: `uuid`, `type`, `issuer`,
`issuanceDate`, `credentialSubject` og `proof`, samt det nye, påkrevde `supports`.
Målposten krever alle sju og tillater ingen andre toppfelter. `issuer` er streng
eller objekt, `type` er en strengliste, `issuanceDate` er RFC3339, og
`credentialSubject` og `proof` er objekter. Deres interne felter er ikke utvidet her.
Dette er ikke en komplett Swift-/VC-wire-kontrakt.

`supports` er en **påstand om hva beviset understøtter**, ikke at det er gyldig.
Objektet krever `entityRef` (entitets-uuid) og `keypaths` (minst én unik, ikke-tom
nøkkelstistreng i eierens EntityData), og tillater bare disse to feltene.
Oppslag fastslår ikke sannhet, gyldighet, utstedertillit eller samtykke.
**`supports` er ikke implementert i Swift VCClaim ennå.**

Eksempelets bevispost er nøklet på `50000000-0000-4000-8000-000000000001` og bærer:

```json
"supports": {
  "entityRef": "10000000-0000-4000-8000-000000000001",
  "keypaths": [
    "relations.identities.20000000-0000-4000-8000-000000000001.domain"
  ]
}
```

Entitetspostens `identityRefs` peker på denne identiteten. Identitetspostens
`proofRefs` peker på bevisets uuid i `proofs.credentials`. Beviset er fiktivt;
`proof: {}` viser bare objektformen og er ingen gyldig kryptografisk signatur.

`proofs.index.byKeypath` beholdes som dokumentert **avledet oppslagsform**:

```json
{
  "relations.identities.20000000-0000-4000-8000-000000000001.domain": [
    "50000000-0000-4000-8000-000000000001"
  ]
}
```

Ved dekoding skal hvert bevis legges i oppslaget under sine `supports.keypaths`;
bevisposten bærer også entitetskonteksten i `supports.entityRef`. Mønsteret er
`entityRepresentationNameReferences`: oppslagsordet ligger på objektet selv
(`name` der, `supports.keypaths` her). Indeksen er ikke persistert sannhet eller
en andre kilde og skal utelates ved lagring. Den finnes derfor ikke i det lagrede
eksempelet. `index`, `byKeypath` og listene under er merket `derived: true`,
`persisted: false`, `storageDomain: memory`, `mutability: read-only` og
`runtimeImplemented: false` i `x-haven`. Dette er dokumentasjonsmetadata;
JSON Schema håndhever ikke lagringsatferd. Dekodingsmønsteret for bevis er
**ikke implementert i Swift ennå**.

De tre gjenværende `proofRefs`-beskrivelsene peker til bevis-uuid-er i
`proofs.credentials`: identitet, tilknytning og foreløpig attributt. Deres
listeformer er uendret, også den historisk åpne formen på listeelementene.
Ferdighetens `evidenceRefs` er fjernet sammen med `person.skills` 25.09. Referanseoppløsning, likhet mellom kartnøkkel og postens
`uuid`, samt nøkkelstiers eksistens og escaping krever separate kontroller.
Validatoren kontrollerer bare det fiktive eksempelets referanser og enkle stier;
den implementerer ingen generell nøkkelstioppløser eller Swift-dekoder.

## Skills er formål — 25.09

En skill er et formål brukeren hevder å kunne oppfylle, i den vanlige `Purpose`-formen.
Grafen er eneste lagring; det finnes ingen egen `Skill`-type eller `SearchPurpose`.
Hele `$defs.PersonProfile.skills` er fjernet, inkludert `evidenceRefs`. Et eksplisitt
`not: {required: [skills]}` avviser nøkkelen selv om profilen ellers er åpen.
Listen beholdes heller ikke som avledet visning i skjemaet.

`Purpose.goal` er fortsatt påkrevd. En skill uten et målbart resultat kan ikke
uttrykkes i denne formen, og det er med vilje. Eksempelets eier hevder å kunne
levere en nettside med nøyaktig tre tilgjengelige sider og null brutte interne
lenker. Noden ligger i `entityRepresentation.purposes`, med vanlig vekt og `value`.
Målkonfigurasjonen beskriver kriteriene; ingen målecelle er implementert eller kjørt.

**Åpen sperre:** `supports.keypaths` kan bære en streng, men en stabil sti til én
formålsnode gjennom vektede lister og `value`/`reference` er ikke kontraktfestet
eller løst av dagens fixture-oppløser. En sti til hele listen er ikke en kobling til
én node. Bevislager og `supports` er uendret; ingen erstatningsfelt er innført.
Se [beslutningens bevis-sperre](BESLUTNING-UUID-OG-GRUPPER-2026-09-22.md#åpen-sperre-2509-bevis-til-en-bestemt-skill-node).

## Ett entitetsregister — 18.11

Entiteter bor i `entities.<entity-uuid>` ved roten, med `kind` (`person`, `organization`, `group`, `event`) og hele `entityRepresentation`. `relations.records.<rel>.subject.entityRef` er påkrevd og peker dit; relasjonsposten bærer ikke egen representasjon. Grupper står i registeret med `kind = group`, og `groups.<uuid>` har bare `members` og `partOf`. Konferanseskiven nøkles `conference.<entity-uuid>`. Perspective bygges fra registeret. Lagring på tvers av iPhone, iPad, Mac og sky er en egen, uskrevet kontrakt. Se [beslutningen](BESLUTNING-ENTITETSREGISTER-2026-11-18.md). Besluttet, ikke implementert i Swift.

## Bevarte sperrer og uavklarte punkter

**`relations.bokprosjekt` er fjernet fra målskjemaet.** Runtime-grunnlaget
`EntityData.review.schema.json` og dagens kode beholder den gamle formen.
Migrering av ekte data gjenstår: det trengs autoritative koblinger fra mottakere
til entitets-uuid-er og fra gamle grupper til gruppe-uuid-er i `groups`.
Det nye fiktive treet er ikke en migrering av brukernes bokprosjekter.

25.09 endrer bare skill-feltet, det eksplisitte forbudet, beskrivelser og metadata.
Beviskontrakten, `Purpose.goal`, vekter, relasjoner og grupper er uendret fra
undergruppesteget. De delte `$defs` er identiske i de to gjeldende skjemaene.
De øvrige spesialiserte undertrærne i `proofs` er bevart.
Åpne detaljer om endpoints, scaffold-tilstedeværelse, identitetslikhet
og wire-eksponering er fortsatt uavklart. De fire konferanseforslagene fra 24.09
i [proposals-2026-09-24.json](proposals-2026-09-24.json) er avgjort av Kjetil 21.11
og innarbeidet i målskjemaet; se avsnittet om konferansen under.
Kortversjon i [SAMMENDRAG-KONFERANSEDELING-2026-09-24.md](SAMMENDRAG-KONFERANSEDELING-2026-09-24.md).
[16.09-notatet](OPPDATERT-ETTER-GJENNOMGANG-2026-09-16.md) beskriver det historiske
mellomsteget; det er ikke en konkurrerende gjeldende målform.

## Konferansen som entitet (21.11)

Kilde: CellProtocolDocuments Book 37 §7b og `Book/conference_entity_template_v0.json`.
Bygger på entitetsregisteret fra 18.11: konferansen er en post i `entities` med
`kind = event`, og arrangøren er en gruppe-entitet.

- `conference.<entity-uuid>` er deltakerens egen post. Den har fire nye valgfrie felt:
  `role`, `matchConsent`, `proofRefs` og `entityRepresentationRefs`
  (entitets-uuid i `entities` eller `cell:///…`). Valgte sesjoner ligger i
  `agenda.choices` (besluttet 15.12; `agendaChoices` fra 21.11 er tatt ut og avvises). De tolv eldre feltene fra 18.11
  står uendret ved siden av. Andre nøkler er gyldige utvidelser. En innebygd
  EntityRepresentation avvises hvor som helst under posten.
- `groups.<uuid>` har fått valgfri `admins`, for arrangørgruppen.
- Konferansens egne data bruker `event` og `template` (`event` krever `ownedBy` og
  `template`), `surfaces` og de reserverte røttene fra malen.
- Skjemaet kontrollerer ikke at en administrator er medlem, at `partOf` er uten
  sykler eller at malversjonen finnes. Dekoderen må gjøre det. Referansekontrollen i
  byggesteget kontrollerer administratorer, bevis- og entitetsreferanser i eksempelet.

Ikke avklart (også i `x-haven.deferredDecisions`): migrering av de eldre feltene, én form for `proofRefs` (bevis-uuid eller
`proofs.credentials.<id>`), innholdet i `matchConsent` og i deltakerbeviset.
Grant-betingelsen hører til Agreement-laget og står ikke i skjemaet.
Ingenting er implementert i Swift.

## Omtaler og agenda — 15.12

`chat-mention`, `mention.observed` og `sourceChronicleRef` fra 11.12 (implementert i Swift) er nå et byggesteg; de falt ut av skjemaene da PR 141 bygde dem på nytt. Valgte sesjoner ligger i `conference.<entity-uuid>.agenda.choices`. Se [beslutningen](BESLUTNING-AGENDA-OG-OMTALER-2026-12-15.md), som også dokumenterer at PR 141 ble merget uten gjennomgang.

## Vektet entitetsreferanse — 15.12

Vekten på en relasjon kommer fra `Weighted` (`Sources/CellBase/PurposeAndInterest`). `relations.records.<rel>.subject.entityRef` er en `Weighted` i referanseform, `{ "weight": …, "reference": "<entity-uuid>" }`. Innebygd `value` og den rene uuid-strengen avvises. Se [beslutningen](BESLUTNING-VEKTET-ENTITETSREFERANSE-2026-12-15.md). Besluttet, ikke implementert i Swift.

## Reproduksjon og kontroll

Fra denne mappen, med [requirements-target.txt](requirements-target.txt) installert:

```sh
python -B -O apply_decisions_2026_12_15_weighted_entity_ref.py
python -B -O validate_decisions_2026_12_15_weighted_entity_ref.py
```

Hele kjeden 16.09 → 22.09 → 23.09 → undergrupper → skills som formål → entitetsregister → konferanse → omtaler og agenda → vektet entitetsreferanse bygges i minnet før noe
skrives. Manglende mål, uventet inngangsform og gjentatt anvendelse gir feil,
også med `python -O`. Ny bygging fra runtime-grunnlaget gir identiske byte.
Ikke kjør et tidligere byggesteg alene mot gjeldende filer; det skriver en
historisk mellomform. `build_v2_schema.py` brukes ikke.

I dette miljøet brukes den eksisterende lokale Ajv-banen eksplisitt:

```sh
export ENTITYDATA_AJV_MODULE=/usr/local/lib/node_modules/@nestjs/cli/node_modules/ajv
export ENTITYDATA_AJV_FORMATS_MODULE=/usr/local/lib/node_modules/@nestjs/cli/node_modules/ajv-formats
python3 -B -O apply_decisions_2026_12_15_weighted_entity_ref.py
python3 -B -O validate_decisions_2026_12_15_weighted_entity_ref.py
```

Begge validatorbaner kontrollerer formater. Se faktisk motor, positive/negative
kontroller og filsummer i [TARGET-VALIDATION-2026-12-15-WEIGHTED-ENTITY-REF.json](TARGET-VALIDATION-2026-12-15-WEIGHTED-ENTITY-REF.json)
(omtaler og agenda: [TARGET-VALIDATION-2026-12-15-MENTIONS-AGENDA.json](TARGET-VALIDATION-2026-12-15-MENTIONS-AGENDA.json))
(21.11: [TARGET-VALIDATION-2026-11-21-CONFERENCE.json](TARGET-VALIDATION-2026-11-21-CONFERENCE.json))
(25.09: [TARGET-VALIDATION-2026-09-25-SKILLS.json](TARGET-VALIDATION-2026-09-25-SKILLS.json))
og [jobbrapporten](../../../CellProtocolDocuments/Deliverables/SKILLS_SOM_FORMAAL_2026-09-25.md).
Den nye suiten kjører også de uendrede 22.09-/23.09- og undergruppesuitene på deres historiske
målform i en midlertidig kopi. Gjeldende mål og historiske resultatfiler overskrives ikke.

**Visualiseringssjekkene: ikke kjørt.** Den historiske suiten leser utdaterte
16.09/17.09-artefakter utenfor repoet. Oppdaterte 25.09-artefakter og en
oppdatert suite mangler. Swift/runtime, ekte dekoding og migrering er også
**ikke kjørt**: denne oppgaven endrer dokumentasjon og målskjema.
