# Beslutning 18.12.2026: lagringskontrakt for entitetsdata (`entities.storageContract`)

Status: besluttet som formål og kontrakt (G1 18.12 18:16, G2 18.12 21:50 Oslo). Ikke implementert i Swift. Skjemaendringen gjøres som byggesteg (`apply_decisions_2026_12_18_storage_contract.py`), aldri for hånd.

PDD: CellProtocolDocuments/Deliverables/PDD_entitetsdata-plassering_2026-12-18/ (purposeRef-rot `purpose://candidate.entitetsdata-plassering.root`).

## Kjetils ord

18.12.2026 14:08: «Entitydata er en distribuert database - alt skal ikke synkes til alle scaffolds jeg har utvidet til. Det dataene kan ligge hvor som helst og ha en source of truth - caching er lov - entitetsdataene må organiseres ut ifra hvilket nivå av tilgang brukeren trenger til dem. Dette bør føre til at dataene migrerer mot en skyløsning. Om brukeren prøver å lese data fra en keypath som ikke resolver fordi det leder til et scaffold som er utilgjengelig og det eksisterer et alternativ som oppfyller tilgjengelighet med høyere vekting så er det et signal på at det bør flyttes.»

18.12.2026 18:13 (ved G1): «… tanken med keypaths er at de kan resolve til en annen celle og det gjøres lazy og semiflyktig. Det er bortkastet å holde koblingen om ressursene med å holde den oppe overstiger kostnaden ved å holde dem oppe.»

18.12.2026 21:50 (ved G2): «Hust at keypaths resolves rekursift nedover og sender videre nedover den delen av path-en som ikke er konsumert. se set/get i GeneralCell»

Svar på åpne spørsmål (18.12 18:16): flytting styres av policy, standard «spør første gang og oppfordre til å velge en policy»; én sannhetskilde = én plassering med autoritativ journal (ja); vekt fra Weighted, oppdatert fra målt tilgjengelighet, kan låses (ja).

## 1. Begreper

- **Familie**: et keypath-prefiks som plasseres samlet, for eksempel `relations`, `entities`, `conference.<uuid>.agenda`. Første ledd i keypathen er labelen GeneralCell konsumerer.
- **Sannhetskilde (authority)**: den ene cellen som holder den autoritative journalen for en familie (EntityAuthorityCommit). Det er alltid nøyaktig én om gangen.
- **Replika**: admittert kopi av samme journal (EntityAuthorityReplicaAdmission). Gir holdbarhet og lesing, avgjør ingenting alene.
- **Cache**: avledet lesekopi av foldet tilstand med kjent revisjon og TTL. Skriver aldri tilbake som fasit.
- **Plassering**: hvor sannhetskilde, replika og cache for en familie ligger. Plasseringen er alltid en celle innenfor eierens entitet (en celle eieren eier, uansett maskin), eller en celle bak en Agreement.

## 2. Hvordan en keypath når dataene (eksisterende mekanisme)

GeneralCell løser en keypath rekursivt: første ledd konsumeres, resten sendes til cellen som er koblet til under den labelen, og den gjør det samme (GeneralCell.get og set). En celle på et annet scaffold kobles til gjennom CellResolver.cellAtEndpoint, og rekursjonen fortsetter over broen.

Kontrakten bruker dette direkte. En familie plasseres ved at cellen som holder den, kobles til eierens EntityAnchor under familiens label. Ingen ny resolver og ingen sentral tabell.

Koblingen er **lat**: den settes opp ved første oppslag (broen lages og bufres). Den er **semiflyktig**: den holdes bare oppe så lenge det koster mindre enn å sette den opp igjen. Frakobling ved inaktivitet finnes ikke i dag og er en del av WP5.

## 3. Plasseringsposten

Plasseringsposten ligger i eierens egen entitet, under rotnøkkelen `storageContract.placements.<familie>` (ikke under `entities`, der nøklene er entitets-uuid-er; navnet `entities.storageContract` var bare navnet på den utsatte beslutningen). Flyttesignaler ligger i `storageContract.moveSignals[]` og flyttepolicyer i `storageContract.movePolicies.<id>`. Den leses fra entiteten alene; ingen scaffold-register brukes.

| Felt | Type | Betydning |
|---|---|---|
| `family` | string | keypath-prefikset |
| `accessLevel` | enum | `device-only`, `owner-devices`, `always-available`, `shared-by-agreement` |
| `authority` | Weighted `{weight, reference}` | sannhetskilden; `reference` er cellens endepunkt |
| `replicas[]` | Weighted `{weight, reference}` | admitterte kopier av journalen |
| `caches[]` | `{reference, ttlSeconds}` | avledede lesekopier |
| `epoch` | integer | øker ved hver flytting av sannhetskilden |
| `headHash` | string | journalhodet ved siste epoch |
| `weightLocked` | boolean | eieren har låst vektene |
| `movePolicyRef` | string | henvisning til flyttepolicyen (se §6) |

Regler (validatoren håndhever dem):
1. Nøyaktig én `authority` per familie.
2. To familier kan ikke overlappe uten at den lengste vinner (presedens etter lengde) og dette står eksplisitt.
3. En plassering som ikke kan oppfylle `accessLevel` avvises (for eksempel `always-available` på en celle som bare finnes på én enhet).
4. Alle referanser er innenfor eierens entitet eller har en Agreement-referanse.

## 4. Lesing fra kopi

Et svar fra replika eller cache har alltid `role` (`authority`, `replica`, `cache`), `sourceRevision` eller `headHash`, og `ageSeconds`. Cache har TTL; før utløp varsles eieren gjennom RuntimeLifecycle, og etter utløp fjernes cachen automatisk.

## 5. Ingen sletting eller overskriving ved fravær

1. Sletting er en eksplisitt, eiersignert tombstone-operasjon i journalen som navngir postene.
2. Skriving fra en kopi oppgir `basedOnHeadHash`. Har sannhetskilden gått videre, avvises skrivingen med typed `conflict`. Ingen stille «siste skriver vinner».
3. At en post mangler i en kopi, er aldri grunnlag for å slette den i sannhetskilden. Binding RelationsCell.syncToEntity (begge modi) er et kjent brudd; rettingen for de 12 postene eies av Codex 01a28384.

## 6. Utilgjengelig, flyttesignal og flytting

1. **Utilgjengelig er ikke «finnes ikke»**. Når cellen under en label ikke kan nås, skal oppslaget si `unavailable`, ikke falle til `notFound`. I dag svelger GeneralCell.get transportfeilen (`try?`); det endres i WP5.
2. **Vektet alternativ**: ved `unavailable` prøves replikaene i synkende vekt. Svaret merkes med `role` og hvilken plassering som svarte.
3. **Flyttesignal**: når sannhetskilden er utilgjengelig og et alternativ med høyere vekt oppfyller `accessLevel`, registreres `entity.placement.moveSignal` i eierens entitet: familie, fra, til, årsak, antall, tidsvindu. Ingen dataverdier. Ett signal per vindu.
4. **Flyttepolicy**: ligger i eierens entitet. Standardpolicy: første signal gir et spørsmål til eieren med oppfordring om å velge en policy; ingenting flyttes før det.
5. **Flytting**: eierautorisert journaloperasjon. Gammel sannhetskilde forsegles på `epoch`, ny starter fra samme `headHash`, ny er holdbar før kopiene pekes om. Avbrudd gir enten gammel eller ny, aldri to.

## 7. Tilbakekall

Tilbakekall av en Agreement eller replika-admission stopper replikering til plasseringen. Cache der fjernes automatisk. En tilbakekalt plassering svarer `denied` (kastet).

## 8. Ikke besluttet her

- Flettepolicy per familie utover standard eierautoritativt register.
- Konkrete verdier for tidsvindu og frakoblingsterskel (måles i WP5/WP6).
- Kotlin-porting.
