# Skeleton-spesifikasjon

Versjon: `skeleton-spec/1.3-utkast` (18. desember 2026). Status: **utkast**. Normativ for avsnittene som er merket normative nedenfor. Resten er ikke beskrevet normativt ennå.

## Endringslogg

### 1.3-utkast (18. desember 2026)

Chat-komponenter for rikt innhold. Kjetil godkjente 18. desember 2026 de fire tilleggene fra hypotesedokumentet «Chat-komponenter for rikt innhold: hypoteser» (tråden «Foreslå chat-komponenter for rikt innhold»). Fixturene ligger i `Tests/CellBaseTests/Fixtures/SkeletonConformance/1.3-utkast/`. Swift (CellBase) og web (`skeleton-spec-rules.js` i CellScaffold) kjører alle tilfellene.

1. **Tekstformat** (avsnitt 14): nytt felt `format` på `Text`, `"plain"` (standard) eller `"markdown"`. Markdown er et lukket delsett med en normativ blokk- og løpemodell, slik at alle renderere tegner samme svar likt. HTML tolkes aldri. Lenker bare med `http`, `https` og `mailto`.
2. **Video** (avsnitt 15): nytt element. Kontroller vises alltid, ingen autoavspilling, bare `http`/`https`.
3. **Framdrift** (avsnitt 16): ny `Visualization`-type `kind: "progress"`. Status kommer fra cellen (det reaktive mønsteret), aldri fra rendereren. Ikke lastet vises aldri som 0 %.
4. **ComponentSurface `variant`** (avsnitt 17): feltet blir valgfritt med standard `"inline"` og åpen verdi (1.4a). Nye verdier `"compact"` og `"expanded"`.
5. Nye fixturetyper `textFormat`, `videoSource` og `progress` (5.2).

### 1.2-utkast (7. desember 2026)

Svar på Vegars forslag 2–7 (korrespondanse sekvens 68) og spørsmålene i sekvens 71, med Kjetils beslutninger A–E (sekvens 72) og F–K fra 7. desember 2026. Ingen renderer er endret for 1.2. Fixturene ligger i `Tests/CellBaseTests/Fixtures/SkeletonConformance/1.2-utkast/` og er kontrollert mot en egen referanseimplementasjon, ikke mot noen renderer.

1. **Åpne verdier** (1.4a, beslutning A): nye felt med et fast sett strengverdier leses som fri streng. Ukjent verdi eller feil JSON-type gir standardverdien. Gjelder `presentationStyle`, `display.layout` og `inputMode`.
2. **Lesetilstand ved hver lesing** (2.4a): manglende nøkkel betyr *ikke lastet* ved hver lesing, ikke bare den første. Nye fixtures av typen `reads`.
3. **Profilsonen** (2.8): kilden er `person.preferences.timezone` i personens EntityAnchor. Vertsappen gir den til rendereren.
4. **Picker liste og segmentert valg** (avsnitt 8, beslutning D og E): listeoppførselen er normativ. Ny `presentationStyle: "segmented"`, `minimumLabel`, `maximumLabel`. `allowsEmptySelection` beholder standard `true`.
5. **Visualization calendar** (avsnitt 9, beslutning B og E): grunnlaget er normativt, og `display.layout: "timeAxis"` gir dagsplan. Aksen krysser ikke midnatt i denne versjonen.
6. **Rulle til et mål** (avsnitt 10, beslutning C): `scrollTargetKeypath` på `ScrollView`/`List`, og modifikatorene `scrollID`/`scrollIDKeypath`.
7. **Stepper** (avsnitt 11): nytt element, lav prioritet.
8. **`inputMode`** på `TextField` og `TextArea` (avsnitt 12).
9. **`autoDismissSeconds`** på `presentation` (avsnitt 13).
10. Fixtureformatet har nye typer og feltet `decision` (5).
11. **Lesing som feiler** (2.4a, tillegg 8. desember 2026, lovet Vegar i sekvens 81): en lesing som blir nektet, ikke får svar eller blir lukket, gir tilstanden *ikke lastet*. Den er aldri tom og aldri grunnlag for tømming (`sourceNotLoaded`). I fixturene uttrykkes den med `sourceError` (5.1). Ny fil `source-read-error.json` og to nye tilfeller i `reads.json`. Swift (`sourceState(_:readError:context:)`) og web (`skeleton-spec-rules.js`) kjører `source`-tilfellene. Ingen renderer leser ennå feilen fra sin egen lesekanal.
12. **Innslag uten slutt i dagsplanen** (9.4, Kjetil 9. desember 2026): Uten `endAt` varer innslaget ut den viste dagen (24:00 i dagens sone), også på dager med sommertidsovergang. Starter det før dagen, dekker det hele dagen. Det er ikke heldag. Erstatter regelen «én luke lang», og `slotMinutes` styrer ikke lenger lengden på et innslag. Det samme gjelder `endAt` som ikke er etter `startAt` (`endNotAfterStart`). Fixturen `uten-slutt-faar-en-luke` er byttet ut med `uten-slutt-varer-ut-dagen` og fire nye tilfeller, blant dem dager på 23 og 25 timer. `ugyldig-luke-gir-30` tester nå luken med et trykk i rutenettet. `slutt-ikke-etter-start` har fått ny forventning.

**Beslutninger F–K** (Kjetil, 7. desember 2026):

| | Spørsmål | Beslutning | Bakgrunn |
|---|---|---|---|
| F | Hvor Picker sender valget | Én gang til `selectionActionKeypath`, ellers til `selectionStateKeypath` | Swift sender i dag til begge, web bare til handlingen. Samme mønster som `actionKeypath ?? keypath` i TimeInput. |
| G | Picker med `allowsEmptySelection: false` og tom tilstand | Viser ingen valgt verdi. Første valg velges ikke uten at noe sendes | Web velger i dag første rad i visningen uten å sende den. Det viser en verdi cellen ikke har. |
| H | Rekkefølge og `index` for kalenderinnslag | `index` er plassen i `spec.occurrences`. Visningen sorteres etter start | Swift sorterer og sender indeksen i sortert liste, web sender plassen i kilden. Samme trykk gir ulik nyttelast. |
| J | Tømming når kildeverdien ikke er lastet | Sperres med ny kode `sourceNotLoaded` | Uten sperren kan brukeren slette en verdi hen aldri har sett. Regelen gjør et eksisterende element strengere. Etter 1.6 er det en endring av betydning, men Kjetil har valgt å ta den inn i 1.2 som SKAL. Ingen flate er avhengig av å kunne tømme et felt som ikke er lastet. |
| K | Standardsone for `calendar` uten `timezone` | Brukerens sone (2.8) | Swift og web bruker i dag `UTC`. Et innslag kl. 07.00 i Oslo vises da som 06.00. |

### 1.1-utkast (4. desember 2026)

Svar på Vegars innspill til 1.0-utkast, avklart av Kjetil 4. desember 2026.

1. **Picker `kind`** (2.7): `Picker` med `kind: "time"` eller `kind: "date"` oppfører seg nøyaktig som TimeInput/DateInput, med samme felt og regler. Verdien leses fra Pickers `keypath`. Uten `kind` gjelder Pickers listeoppførsel. Ukjent `kind` gir Unsupported. TimeInput og DateInput er fortsatt de kanoniske navnene.
2. **`minKeypath`/`maxKeypath`** (2.1, 2.3a): grenser kan hentes fra en keypath i tillegg til de bokstavelige `min`/`max`. En gyldig keypath-verdi vinner over den bokstavelige. Ugyldig keypath-verdi er en konfigurasjonsfeil. En grense som ikke er lastet ennå, er ukjent og sperrer bekreftelse (`boundsNotLoaded`).
3. Tømming gir fortsatt `null`. Verdier utenfor steg eller grenser avvises fortsatt, uten avrunding.
4. **`timeZone`** (2.8): nytt valgfritt felt, `"floating"` (standard, som i 1.0) eller `"user"`. Med `"user"` er verdien et RFC 3339-tidsstempel som vises og redigeres i brukerens sone og sendes som UTC (`Z`). Ny valideringskode `nonexistentLocalTime` og konfigurasjonsfeil `invalidTimeZone`.
5. **Chart** (4.4, 4.6): `yMin`/`yMax` er fortsatt flate felt. Minstehøyde for stolper SKAL nå også gjelde med fast akse: 2 % av plothøyden, og minst ett synlig nivå for verdier som ikke ligger på grunnlinjen. Råverdi og klippmerke er uendret. Akseverdier er endret fra SKAL til KAN.
6. Versjon `skeleton-spec/1.1-utkast`. Fixturene har fått feltet `context` (5) og filen `picker-kind.json`.

### 1.0-utkast (3. desember 2026)

Første normative utkast: rammeverk, TimeInput, DateInput og fast verdiakse i chart.

Skeleton-definisjonen er fasit. Den sier hvilke elementer og felt som er støttet, og hvordan de skal tolkes, slik at alle renderere (SwiftUI, web, Kotlin og senere språk) tegner opp det samme. Når en renderer og denne spesifikasjonen er uenige, er det rendereren som har feil.

## 0. Nøkkelord

Ordene **SKAL**, **SKAL IKKE**, **BØR**, **BØR IKKE** og **KAN** har samme betydning som MUST, MUST NOT, SHOULD, SHOULD NOT og MAY i RFC 2119.

## 1. Rammeverk (normativt)

### 1.1 Hva samsvar betyr

En renderer er i samsvar med `skeleton-spec/1.2-utkast` for et element når

1. den dekoder elementet slik avsnittet for elementet sier,
2. den gir samme utfall som samsvarsfixturene for elementet (avsnitt 5), og
3. den synlige oppførselen og det den sender følger de normative reglene i avsnittet.

Pikselidentisk grafikk er ikke et krav. Samme betydning er et krav: samme verdier, samme grenser, samme feil og samme payload.

En renderer SKAL oppgi hvilke elementer den er i samsvar med. Et element som ikke er nevnt, regnes som ikke støttet.

### 1.2 Elementinnpakning

Et Skeleton-element er et JSON-objekt med nøyaktig én nøkkel. Nøkkelen er elementnavnet i UpperCamelCase, og verdien er et objekt med elementets felt:

```json
{ "TimeInput": { "keypath": "sleep.start", "minuteStep": 15 } }
```

Feltnavn er lowerCamelCase. Et objekt med null eller flere enn én nøkkel der et element er ventet, SKAL behandles som et ukjent element (1.3).

### 1.3 Ukjente elementer

Et elementnavn rendereren ikke kjenner, SKAL gi en synlig Unsupported-visning på elementets plass. Visningen BØR vise elementnavnet. Rendereren SKAL IKKE krasje, og SKAL IKKE fjerne elementet uten å vise noe. Søsken og forelder SKAL tegnes som vanlig.

Det samme gjelder et kjent element som ikke kan dekodes fordi et påkrevd felt mangler eller har feil JSON-type: det SKAL vises som Unsupported med elementnavnet og en grunn.

Merk (kjent avvik, ikke normativt): Swift-dekoderen kan i dag oppgi feil `elementType` for et ukjent element hvis elementobjektet har nøyaktig ett felt. Fixturene bruker derfor ukjente elementer med to felt. Se RC-rapporten.

### 1.4 Ukjente felt

Et felt rendereren ikke kjenner i et kjent element, SKAL ignoreres. Det SKAL IKKE gjøre elementet ugyldig. Et valgfritt `id` som ikke er en gyldig UUID, SKAL også ignoreres for TimeInput og DateInput (rendereren lager sin egen identitet).

### 1.4a Åpne verdier (ny i 1.2)

Et felt som er innført fra og med 1.2 og har et fast sett strengverdier, er en *åpen verdi*. Det gjelder `presentationStyle` (8), `display.layout` (9) og `inputMode` (12).

- En åpen verdi SKAL leses som fri streng, ikke som lukket oppramsing.
- En ukjent verdi, eller en annen JSON-type enn streng, SKAL gi feltets standardverdi. Elementet SKAL IKKE bli ugyldig.
- Rendereren BØR gi diagnostikk for en ukjent verdi.

Felt som allerede er lukkede verdier i 1.1 (`selectionPayloadMode`, `presentation.kind`, `timeZone`), beholder dagens regel. Å endre dem ville endre betydning (1.6).

### 1.5 `spec` i Visualization

`Visualization.spec` er et åpent objekt som tolkes etter `kind`. Ukjente felt i `spec` SKAL ignoreres. Nye felt i `spec` legges til gjennom denne spesifikasjonen, slik `yMin`/`yMax` er lagt til i avsnitt 4.

En eldre renderer som ikke kjenner et nytt `spec`-felt, tegner diagrammet med sin gamle betydning. Det er strukturell kompatibilitet, ikke lik betydning. Konfigurasjoner som er avhengige av et nytt felt for å bli forstått riktig (for eksempel fast akse for sammenligning), BØR bare distribueres til klienter som oppgir samsvar for feltet.

### 1.6 Versjonering og nye elementer

- Versjonen skrives `skeleton-spec/<hoved>.<minor>[-utkast]`. Et nytt element eller et nytt valgfritt felt øker minor. En endring av betydningen til et eksisterende felt øker hoved.
- Et nytt element eller felt SKAL først beskrives her, med samsvarsfixtures, **før** renderer-kode skrives. Renderer-koden skal deretter få fixturene grønne.
- Plattformuavhengige regler (parse, validering, payload, akseberegning) BØR ligge i én ren funksjon per språk, testet av de samme fixturene, slik at rendereren bare tegner.

## 2. TimeInput (normativt)

Klokkeslett med eksplisitt bekreftelse. Standard er et lokalt klokkeslett uten sone (`timeZone: "floating"`); med `timeZone: "user"` er verdien et tidspunkt (2.8).

### 2.1 Felt

| Felt | Type | Påkrevd | Standard | Betydning |
|---|---|---|---|---|
| `id` | UUID-streng | nei | ny | Identitet i treet. |
| `label` | streng | nei | ingen | Synlig ledetekst. |
| `keypath` | streng | **ja** | – | Leser gjeldende verdi. |
| `actionKeypath` | streng | nei | `keypath` | Der bekreftelsen skrives. |
| `min` | `"HH:mm"` | nei | ingen | Tidligste tillatte verdi, inklusiv. |
| `max` | `"HH:mm"` | nei | ingen | Seneste tillatte verdi, inklusiv. |
| `minKeypath` | streng | nei | ingen | Keypath som gir tidligste tillatte verdi (2.3a). Ny i 1.1. |
| `maxKeypath` | streng | nei | ingen | Keypath som gir seneste tillatte verdi (2.3a). Ny i 1.1. |
| `allowsEmpty` | bool | nei | `false` | Om feltet kan tømmes til null. |
| `minuteStep` | heltall | nei | `1` | Minuttsteg, forankret på hel time. |
| `timeZone` | `"floating"` \| `"user"` | nei | `"floating"` | Hvordan verdien tolkes (2.8). Ny i 1.1. |
| `modifiers` | objekt | nei | ingen | Vanlige Skeleton-modifikatorer. |

`min` og `max` er bokstavelige verdier i det lokale formatet (`HH:mm`). `minKeypath` og `maxKeypath` er referanser. Samme streng SKAL IKKE tolkes som både verdi og referanse.

### 2.2 Verdi

- Verdien er en streng på nøyaktig formen `HH:mm`: to sifre time `00`–`23`, kolon, to sifre minutt `00`–`59`. Ingen sekunder, ingen tidssone, ingen andre skrivemåter (`7:30`, `07:30:00`, `24:00` er ugyldige).
- Med `timeZone: "floating"` (standard) er verdien et lokalt klokkeslett. Rendereren SKAL IKKE konvertere til eller fra UTC eller noen annen tidssone. Lokalisering (12-timers visning, språk) gjelder bare visningen; det som leses og sendes er alltid `HH:mm`.
- Med `timeZone: "user"` gjelder 2.8 i stedet.
- Tom verdi er JSON `null`, aldri `""`. Tom streng er ugyldig format.

### 2.3 Konfigurasjonsfeil

Følgende er feil i Skeleton-definisjonen, ikke i brukerens verdi:

| Kode | Når |
|---|---|
| `invalidMin` | `min` er ikke gyldig `HH:mm`. |
| `invalidMax` | `max` er ikke gyldig `HH:mm`. |
| `invalidMinKeypathValue` | verdien fra `minKeypath` er lastet, men er verken `null` eller gyldig `HH:mm` (2.3a). |
| `invalidMaxKeypathValue` | verdien fra `maxKeypath` er lastet, men er verken `null` eller gyldig `HH:mm` (2.3a). |
| `minGreaterThanMax` | begge *virksomme* grenser (2.3a) er kjente og gyldige, og min er etter max. |
| `invalidMinuteStep` | `minuteStep` er ikke et positivt heltall som går opp i 60 (1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60). |
| `invalidTimeZone` | `timeZone` er oppgitt og er verken `"floating"` eller `"user"`. |

Kodene rapporteres i rekkefølgen i tabellen.

Ved konfigurasjonsfeil SKAL elementet vises med feilen synlig, og bekreftelse SKAL være sperret. Rendereren SKAL IKKE stille droppe grensene og fortsette.

`min`/`max` gjelder samme døgn. Et intervall over midnatt (for eksempel 22:00–06:00) er ikke støttet i denne versjonen og gir `minGreaterThanMax`.

Et `minuteStep` med feil JSON-type (for eksempel en streng) gjør at elementet ikke kan dekodes, og det vises som Unsupported (1.3).

### 2.3a Grenser fra keypath (ny i 1.1)

For hver side (min og max) finner rendereren den *virksomme* grensen slik:

| `…Keypath` | Verdien som er lest | Virksom grense |
|---|---|---|
| ikke oppgitt | – | den bokstavelige (`min`/`max`), om den er gyldig |
| oppgitt | ikke lastet ennå (nøkkelen mangler) | **ukjent**: bekreftelse SKAL sperres med `boundsNotLoaded`, også tømming |
| oppgitt | JSON `null` | den bokstavelige (`min`/`max`), om den finnes |
| oppgitt | gyldig streng i elementets lokale format | keypath-verdien; den **vinner** over den bokstavelige |
| oppgitt | alt annet (feil format, umulig dato, tall, objekt) | konfigurasjonsfeil `invalidMinKeypathValue`/`invalidMaxKeypathValue` |

Grenseverdier er alltid i det lokale formatet (`HH:mm` eller `yyyy-MM-dd`), også med `timeZone: "user"`. Rendereren SKAL lese grensene på nytt når de endres, og SKAL sjekke kandidaten mot grensene slik de er ved bekreftelse. Kildeverdien (2.4) sjekkes mot de grensene som er kjent; en ukjent grense gjør ikke kildeverdien ugyldig.

### 2.4 Kildeverdi (det som leses fra `keypath`)

Rendereren SKAL skille mellom disse tilstandene:

| Tilstand | Kilde | Visning |
|---|---|---|
| `notLoaded` | nøkkelen mangler, eller verdien er ikke lastet ennå | ikke lastet; ikke det samme som tom |
| `empty` | JSON `null` | tom |
| `valid` | gyldig streng innenfor grenser og steg | verdien (med `"user"`: i brukerens sone, 2.8) |
| `invalid` | alt annet (feil format, utenfor grense, utenfor steg, annen JSON-type) | verdien merket ugyldig, med grunn |

En ugyldig kildeverdi SKAL vises som ugyldig. Rendereren SKAL IKKE endre, runde av eller skrive den tilbake. `empty` er en tilstand, ikke en feil, også når `allowsEmpty` er `false`.

### 2.4a Lesetilstand ved hver lesing (ny i 1.2)

Tilstandene i 2.3a og 2.4 gjelder **hver** lesing, ikke bare den første. Det gjelder også grenser fra keypath og alle andre verdier som leses fra en keypath (8.4, 10.2, 11.2).

- En nøkkel som manglet ved forrige lesing og nå er `null`, er tom.
- En nøkkel som var lastet, og som mangler ved en senere lesing, er *ikke lastet* igjen. Rendereren SKAL IKKE gjøre den om til `null`, og SKAL IKKE fortsette å bruke den gamle verdien.
- Kan en runtime ikke skille manglende nøkkel fra `null`, SKAL den regne verdien som ikke lastet. Det er den trygge feilen: bekreftelse sperres (`boundsNotLoaded`) til verdien kommer. Den motsatte feilen fjerner en grense uten varsel, og viser en verdi som ikke er lastet, som tom.
- **En lesing som feiler, er ikke lastet** (tillegg 8. desember 2026). Det gjelder når lesingen blir nektet, ikke får svar innen runtimens frist, eller når forbindelsen lukkes før svaret kommer. Det gjelder også om runtimen har en verdi fra en tidligere lesing. Den verdien SKAL IKKE vises som gjeldende. En lesing som feiler, SKAL IKKE gi tilstanden `empty`, og den SKAL IKKE gjøres om til `null`. Tømming sperres derfor med `sourceNotLoaded` (2.6), mens bekreftelse av en ny verdi fortsatt er tillatt. En grense fra keypath som ikke kan leses, er ikke lastet (`boundsNotLoaded`, 2.3a). Feilen SKAL vises som *ikke lastet*, eventuelt med grunnen. Den er ingen konfigurasjonsfeil. En ny vellykket lesing gjelder igjen.
- Fixtures av typen `reads` (5) sender lesingene i rekkefølge. Runneren SKAL kjøre dem gjennom samme lag som rendereren bruker til å lese og huske verdier, ikke bare gjennom den rene regelfunksjonen.

Bakgrunn: Kotlin-resolveren ga etter første lesing `null` for en manglende nøkkel (sekvens 71). Med `allowsEmpty` kunne brukeren da tømme et felt som bare ikke var lastet, og scaffoldet ville lese `null` som en bevisst sletting.

### 2.5 Bekreftelse og payload

- Brukeren redigerer et utkast. Å åpne velgeren, rulle, skrive og avbryte SKAL IKKE sende noe.
- Bekreftelse er en eksplisitt handling (knapp eller tilsvarende). En vellykket bekreftelse SKAL sende **nøyaktig én** verdi til `actionKeypath`, eller til `keypath` når `actionKeypath` mangler. Verdien er strengen `"HH:mm"` (med `"user"`: et UTC-tidsstempel, 2.8), eller JSON `null` ved tømming.
- Når `actionKeypath` er oppgitt, SKAL rendereren IKKE i tillegg skrive til `keypath`. Cellen bak `actionKeypath` validerer og publiserer bekreftet tilstand, som rendereren så leser fra `keypath`.
- Tømming er bare tillatt når `allowsEmpty` er `true`. Ellers SKAL den avvises med `emptyNotAllowed`. Fra 1.2 er tømming heller ikke tillatt mens kildeverdien ikke er lastet (`sourceNotLoaded`, 2.6).
- Null SKAL overleve hele skrivebanen som en verdi. En renderer SKAL IKKE gjøre `null` om til «ingen payload».

### 2.6 Validering ved bekreftelse

Kandidaten valideres i denne rekkefølgen, og første feil gjelder:

1. konfigurasjonsfeil → `configuration`
2. en grense fra keypath er ikke lastet → `boundsNotLoaded` (2.3a)
3. tømming mens kildeverdien er `notLoaded` (2.4, 2.4a) → `sourceNotLoaded` (ny i 1.2, beslutning J). Bekreftelse av en ny verdi er fortsatt tillatt, siden brukeren ser at verdien ikke er lastet.
4. tømming uten `allowsEmpty` → `emptyNotAllowed`
5. format → `invalidFormat`
6. under virksom min → `belowMin`
7. over virksom max → `aboveMax`
8. ikke på steg → `offStep`: minuttallet må være delelig med `minuteStep` (forankret på hel time, altså `minute % minuteStep == 0`).
9. bare med `timeZone: "user"`: klokkeslettet finnes ikke den dagen i brukerens sone (sommertid) → `nonexistentLocalTime` (2.8)

En avvist bekreftelse SKAL vise en forståelig feil og beholde utkastet. Rendereren SKAL IKKE runde av eller flytte verdien til nærmeste gyldige. Validering SKAL gjelde både valg i velger og manuell inntasting. Deaktiverte valg i en native velger er ikke nok alene.

Merknad til web: `<input type="time" step>` bruker sekunder og tillater avrunding i nettleseren. `step = minuteStep*60` alene oppfyller derfor ikke kravet; regelen over må i tillegg håndheves før sending.

### 2.7 Picker med `kind` (ny i 1.1)

`Picker` har et valgfritt felt `kind`:

| `kind` | Betydning |
|---|---|
| fraværende eller `null` | Pickers vanlige listeoppførsel (ikke normativt beskrevet ennå, avsnitt 6). |
| `"time"` | Nøyaktig som TimeInput: samme felt, regler, feilkoder og payload. Verdien leses fra Pickers `keypath`. |
| `"date"` | Nøyaktig som DateInput, på samme måte. |
| alt annet | Unsupported med elementnavnet `Picker` og en grunn (1.3). |

```json
{ "Picker": { "kind": "time", "keypath": "sleep.start", "minuteStep": 15 } }
```

er det samme som `{ "TimeInput": { "keypath": "sleep.start", "minuteStep": 15 } }`. Listefeltene til Picker (`elements`, `selectionActionKeypath` osv.) er ukjente felt når `kind` er satt, og SKAL ignoreres (1.4). TimeInput og DateInput er de kanoniske navnene og BØR brukes i nye definisjoner.

### 2.8 Tidssone: `timeZone` (ny i 1.1)

| `timeZone` | Verdi som leses og sendes | Visning og redigering |
|---|---|---|
| `"floating"` (standard) | `HH:mm` / `yyyy-MM-dd`, uten sone | som verdien, uten konvertering (2.2) |
| `"user"` | RFC 3339-tidsstempel med sone | i brukerens sone |

Med `"user"`:

- **Brukerens sone** er IANA-sonen fra brukerprofilen når den er kjent, ellers enhetens sone.
  - Profilsonen (ny i 1.2) er feltet `person.preferences.timezone` i personens egen EntityAnchor (CellScaffold `EntityAnchorDataV1Contract`). Feltet er privat og settes av personen selv.
  - Vertsappen leser feltet og gir sonen til rendereren som kontekst, slik fixturene gjør med `context.userTimeZone`. Skjelettet og cellen SKAL IKKE lese feltet for å avgjøre visningen.
  - Er feltet tomt eller ikke en gyldig IANA-sone, brukes enhetens sone.
  - Profilsonen gjelder også når enheten står i en annen sone, for eksempel på reise.
- **Kildeverdi** SKAL være `yyyy-MM-ddTHH:mm:ss` etterfulgt av `Z` eller `±HH:MM`, med sekunder `00` og uten brøkdeler. Uten sone (`2026-12-04T12:30:00`), bare klokkeslett eller bare dato er `invalidFormat`. En gyldig kildeverdi vises som lokalt klokkeslett (TimeInput) eller lokal dato (DateInput) i brukerens sone.
- **Bekreftelse** sender RFC 3339 i UTC, alltid på formen `yyyy-MM-ddTHH:mm:ssZ`.
  - TimeInput: valgt klokkeslett på *referansedatoen* i brukerens sone. Referansedatoen er den lokale datoen til gjeldende kildeverdi, ellers dagens dato i brukerens sone.
  - DateInput: starten av valgt dag (00:00) i brukerens sone. Finnes ikke 00:00 den dagen, brukes det første lokale minuttet som finnes.
- **Grenser og steg** (`min`, `max`, keypath-grenser, `minuteStep`) gjelder den lokale verdien i brukerens sone.
- **Sommertid.** Et klokkeslett som ikke finnes (vår, for eksempel 02:30 i Europe/Oslo 29. mars 2026) SKAL avvises med `nonexistentLocalTime`. Et klokkeslett som finnes to ganger (høst) SKAL tolkes som det tidligste tidspunktet.

Eksempler (fra fixturene):

| Element | Sone | Lokalt valg | Sendes |
|---|---|---|---|
| DateInput | Europe/Oslo | 2026-03-29 | `2026-03-28T23:00:00Z` |
| DateInput | Europe/Oslo | 2026-03-30 | `2026-03-29T22:00:00Z` |
| DateInput | America/New_York | 2026-12-04 | `2026-12-04T05:00:00Z` |
| TimeInput | Europe/Oslo, 2026-03-29 | 03:00 | `2026-03-29T01:00:00Z` |
| TimeInput | Europe/Oslo, 2026-03-29 | 02:30 | avvist: `nonexistentLocalTime` |
| TimeInput | Europe/Oslo, 2026-10-25 | 02:30 | `2026-10-25T00:30:00Z` (tidligste) |
| TimeInput | America/New_York, 2026-12-04 | 07:30 | `2026-12-04T12:30:00Z` |

## 3. DateInput (normativt)

Gregoriansk kalenderdato med eksplisitt bekreftelse. Alle regler i avsnitt 2 gjelder, med disse forskjellene:

- Felt: som TimeInput (også `minKeypath`, `maxKeypath` og `timeZone`), men uten `minuteStep`. Et `minuteStep` på DateInput er et ukjent felt og SKAL ignoreres (1.4).
- Verdi: nøyaktig `yyyy-MM-dd`, fire sifre år `0001`–`9999`, to sifre måned og dag, og datoen SKAL finnes i den proleptiske gregorianske kalenderen (skuddår: delelig med 4, unntatt hundreår som ikke er delelig med 400). `2023-02-29`, `1900-02-29`, `0000-01-01`, `2026-1-3` og `2026-12-03T00:00` er ugyldige.
- Med `timeZone: "floating"` (standard): ingen tidssone og ingen UTC-konvertering. En dato er ikke et tidspunkt. Rendereren SKAL IKKE avlede datoen fra et tidspunkt i en tidssone.
- Med `timeZone: "user"`: verdien er starten av dagen i brukerens sone, uttrykt i UTC (2.8). Samme tidspunkt kan gi ulik lokal dato i ulike soner.
- `min`/`max` er inklusive datoer i samme format (`yyyy-MM-dd`), også med `"user"`. Feilkoder som i 2.3 (uten `invalidMinuteStep`).
- Valideringsrekkefølge som i 2.6 (uten steg og uten `nonexistentLocalTime`).

To floating-felt, en DateInput og en TimeInput, identifiserer ikke alene et tidspunkt. Bruk `timeZone: "user"` når verdien skal være et tidspunkt. Varighet over sommertid krever fortsatt en egen domenekontrakt.

## 4. Visualization chart: fast verdiakse (normativt)

Gjelder `Visualization` med `kind: "chart"`, både stolpe (`chartType`/`style`/`variant` = `bar`, standard) og linje (`line`).

### 4.1 Felt

`spec.yMin` og `spec.yMax`: flate felt i `spec`, endelige JSON-tall. Det finnes ingen `axis`-gruppe i denne versjonen.

- Et felt som er `null`, regnes som fraværende.
- Et felt som finnes, men ikke er et endelig JSON-tall (for eksempel strengen `"0"`), SKAL ignoreres som om det manglet, med diagnostikk `invalidBound`.

### 4.2 Oppløsning av aksen

La *data* være de synlige verdiene (punkter med `suppressed: true` regnes ikke med). Uten data er dataMin = dataMax = 0.

| Oppgitt | Akse |
|---|---|
| ingen | **automatisk**: rendererens eksisterende oppførsel, uendret. |
| begge, `yMax > yMin` | **fast**: nøyaktig `[yMin, yMax]`. Ingen avrunding til «pene» tall (ingen `niceAxisBound`). |
| begge, `yMax <= yMin` | **automatisk**: begge ignoreres, diagnostikk `invalidRange`. Halve kontrakten SKAL IKKE brukes. |
| bare `yMin` | `yMax = max(dataMax, yMin)`. Blir spennet ≤ 0: `yMax = yMin + 1`, diagnostikk `degenerateSpanAdjusted`. |
| bare `yMax` | `yMin = min(0, dataMin)`. Blir spennet ≤ 0: `yMin = yMax − 1`, diagnostikk `degenerateSpanAdjusted`. |

Den oppgitte grensen brukes alltid eksakt; bare den beregnede siden kan flyttes.

Diagnostikk BØR vises diskret ved diagrammet og SKAL være tilgjengelig for utviklerverktøy.

### 4.3 Normalisering og klipping

For en verdi *v* på en fast akse:

```
posisjon = (v − yMin) / (yMax − yMin)
```

- posisjon > 1: tegnes på 1 (øvre kant), klipp `above`.
- posisjon < 0: tegnes på 0 (nedre kant), klipp `below`.
- ellers: klipp `none`.

Bare tegnekoordinaten klippes. Råverdien SKAL beholdes uendret i etikett, tilgjengelig tekst og handlingspayload.

Et klippet punkt SKAL merkes ved kanten med pil opp (`above`) eller pil ned (`below`), og tilgjengelig tekst SKAL si «over aksen» eller «under aksen» sammen med den faktiske verdien. `suppressed`-merket SKAL IKKE brukes for klipping: `suppressed` betyr at tallet ikke vises eller ikke finnes.

### 4.4 Stolper

- Grunnlinjen er 0 når 0 ligger i `[yMin, yMax]`, ellers nærmeste kant.
- En stolpe går fra grunnlinjen til verdiens (klippede) posisjon. Negative verdier går nedover fra 0.
- Når 0 ligger utenfor spennet, SKAL rendereren markere at aksen er avkortet.
- **Minstehøyde (endret i 1.1).** Også med fast akse SKAL en stolpe for en verdi som ikke ligger på grunnlinjen, være minst 2 % av plothøyden, og minst ett synlig nivå (1 punkt / 1 piksel). Stolpen starter alltid på grunnlinjen og vokser bort fra den; den klemmes mot plotkanten og krysser aldri grunnlinjen. I normaliserte enheter (fixturene, `bars`):

  ```
  høyde = max(|posisjon − grunnlinje|, 0.02)
  opp:  [grunnlinje, min(grunnlinje + høyde, 1)]
  ned:  [max(grunnlinje − høyde, 0), grunnlinje]
  ```

  En verdi hvis posisjon er lik grunnlinjens, får høyde 0 og BØR vises med et separat nullmerke. Det gjelder også en klippet verdi som ender på grunnlinjen (for eksempel `below` på en avkortet akse); klippmerket viser den.
- Råverdien og klippmerket (4.3) er uendret: minstehøyden endrer bare tegningen. Merket for verdier utenfor aksen er det samme overalt.
- Treffområdet KAN være større enn stolpen.

### 4.5 Linjer

- Punkter plasseres med samme normalisering som i 4.3. Et klippet punkt tegnes på kanten med merke.
- Et `suppressed` punkt bryter fortsatt linjen, som før.
- Et linjestykke der minst ett endepunkt er klippet, BØR tegnes slik at det ikke ser ut som en målt verdi langs kanten (for eksempel stiplet). Kunstige platåer ved kanten SKAL IKKE framstå som målinger.
- Ett enkelt datapunkt plasseres med samme regel.

### 4.6 Akseverdier

Endret i 1.1 fra SKAL til KAN. Med fast akse KAN rendereren vise nedre (`yMin`) og øvre (`yMax`) akseverdi, og 0 når 0 ligger strengt inne i spennet (de *anbefalte* akseverdiene, `recommendedTicks` i fixturene). Det gjelder både stolpe og linje. Flere mellomverdier KAN vises når det er plass. Avkortet akse SKAL fortsatt markeres (4.4).

## 5. Samsvarsfixtures

Fixturene ligger i `Tests/CellBaseTests/Fixtures/SkeletonConformance/` i CellProtocol. Hver fil er JSON:

```json
{
  "format": "skeleton-conformance/1",
  "spec": "skeleton-spec/1.1-utkast",
  "section": "TimeInput",
  "description": "…",
  "cases": [ { "name": "…", "kind": "decode|confirm|source|chartAxis", … } ]
}
```

En runner i et hvilket som helst språk SKAL kjøre alle filene og alle tilfellene. Tall sammenlignes med toleranse 1e-9.

| `kind` | Inndata | `expect` |
|---|---|---|
| `decode` | `skeleton`: et innpakket element; valgfritt `context` | `element`: elementnavn etter dekoding (`Unsupported` for ukjent/ugyldig; Picker med `kind` gir `TimeInput`/`DateInput`); `elementType` for Unsupported; `children`: navn på barn (VStack); `fields`: dekodet modell med standardverdier anvendt (`confirmTarget` = `actionKeypath ?? keypath`; `timeZoneMode` = virksom modus; fraværende = `null`); `configurationErrors`: koder fra 2.3 i tabellens rekkefølge. |
| `confirm` | `skeleton`, `candidate`: lokal streng (`HH:mm`/`yyyy-MM-dd`), eller `null` for tømming; valgfritt `context` | `accepted`; ved ja `target` og `payload` (streng eller `null`); ved nei `error` (kode fra 2.6), og ved `configuration` eventuelt `configurationErrors`. |
| `source` | `skeleton`, `source`: verdien som leses. **Fraværende nøkkel** betyr ikke lastet; `null` betyr JSON null. Valgfritt `context` | `state` (2.4); når gyldig `value` (normalisert kontraktverdi; med `"user"` i UTC) og `local` (det som vises); `reason` (kode fra 2.6) når ugyldig. |
| `chartAxis` | `spec`: chart-spec; `values`: synlige dataverdier | `mode` (`automatic`/`fixed`); `diagnostics`: koder fra 4.1–4.2 i rekkefølge; ved `fixed` også `yMin`, `yMax`, `baseline`, `truncated`, `recommendedTicks` (4.6), `placements`: `{value, position, clip}` (4.3) og `bars`: `{value, bottom, top}` i normaliserte enheter (4.4). |

`context` (ny i 1.1) beskriver det rendereren vet ved sjekken:

| Felt | Betydning | Når fraværende |
|---|---|---|
| `values` | verdier lest for `minKeypath`/`maxKeypath`. En nøkkel som mangler betyr *ikke lastet*; `null` betyr JSON null. | ingen grenseverdier lastet |
| `userTimeZone` | brukerens IANA-sone | `UTC` (tilfeller uten `"user"` avhenger ikke av den) |
| `referenceDate` | referansedato for TimeInput med `"user"` (2.8) | dagens dato; fixturene oppgir den alltid |

Swift-runneren er `Tests/CellBaseTests/SkeletonConformanceTests.swift`. Den rene Swift-logikken er `SkeletonTimeInput`/`SkeletonDateInput` (`Sources/CellBase/Skeleton/SkeletonTemporalInput.swift`) og `SkeletonChartAxis.resolve(spec:values:)` (`Sources/CellBase/Skeleton/SkeletonChartAxis.swift`).

Fixturene dekker ikke synlig tegning (piler, akseetiketter, stiplet linje). Det må verifiseres per renderer med bilder eller GUI-test.

### 5.1 Nytt i 1.2

Fixturene for 1.2 ligger i undermappen `1.2-utkast/` og har `"spec": "skeleton-spec/1.2-utkast"`. De er kontrollert mot en egen referanseimplementasjon, ikke mot noen renderer. Nye typer:

| `kind` | Inndata | `expect` |
|---|---|---|
| `reads` | `skeleton` (TimeInput/DateInput); `reads`: lesinger i rekkefølge, hver med `values` (som `context.values`), eventuelt `source` (fraværende = ikke lastet) og eventuelt `sourceError`; valgfritt `candidate` | `sourceState` etter siste lesing; med `candidate` også som `confirm` |
| `source` | som i 1.1, pluss valgfritt `sourceError` | `state` (2.4). Med `sourceError` alltid `notLoaded` |
| `pickerTap` | `skeleton`; `selectedIndex` (gjeldende, `null` = ingen); `tapped`: plass, eller `null` for «ingen valgt» | `sent`; ved ja `target` og `payload` |
| `pickerState` | `skeleton`; `state` (fraværende = ikke lastet) | `state` (`notLoaded`/`empty`/`selected`/`unmatched`) og `selectedIndex` |
| `calendarDay` | `spec`; valgfritt `context.userTimeZone`; valgfritt `tap`: `{"slot": "HH:mm"}` eller `{"occurrence": id}` | `layout`, `axisStartMinute`, `axisEndMinute`, `blocks` (`id`, `startMinute`, `endMinute`, `column`, `columns`, eventuelt `continues`) i rekkefølgen fra 9.3, `allDay` (id-er), `nonexistentRanges`, `diagnostics`, og ved trykk `payload` |
| `scrollTarget` | `skeleton`; `values`; valgfritt `remembered`; for `List` også `rows` og `rowModifiers` | `target` (`{"path": [...]}` ned gjennom `elements`, `{"row": n}` for `List`, eller `null`) og `diagnostics` |
| `stepperTap` | `skeleton`; `source` (fraværende = ikke lastet); `direction` (`up`/`down`) | `accepted`; ved ja `target` og `payloadText` (sammenlignes som tekst); ved nei `reason` og eventuelt `configurationErrors` |
| `presentationTimer` | `skeleton`; `events` (`at` i sekunder, `event`: `shown`, `hidden`, `focusStart`, `focusEnd`, `hoverStart`, `hoverEnd`, `assistiveOn`); `until` | `closes` (`at`, `target`, `reason`) og `diagnostics` |

**Lesefeil i fixturene.** `"sourceError": "denied" | "timeout" | "closed"` betyr at lesingen av `keypath` feilet: den ble nektet, fikk ikke svar, eller forbindelsen ble lukket. Feltet står på et `source`-tilfelle eller på én lesing i `reads`. Er det satt, er `source` i samme tilfelle eller lesing en gammel verdi runtimen kan ha husket. Den SKAL IKKE brukes. En runner SKAL kjenne de tre verdiene og feile på andre. En runtime trenger ikke skille mellom grunnene; alle tre gir `notLoaded`. Grunnen er med for at runtimen skal kunne vise den. Lesefeil for en grense fra keypath uttrykkes som før, med en nøkkel som mangler i `values`.

`decode` utvides med feltene `presentationStyle`, `allowsEmptySelection`, `selectionMode`, `confirmTarget` og `optionLabels` for Picker, med `inputMode` for TextField og TextArea, og med Stepper.

Et tilfelle med feltet `decision` viser hvordan et åpent valg er tenkt løst, og en runner SKAL hoppe over det til valget er avgjort. I 1.2 er alle valg avgjort, så ingen tilfeller har feltet.

## 6. Elementer som ikke er normativt beskrevet ennå

Disse elementene finnes i Swift-modellen (Stepper finnes ikke ennå; Video finnes fra 1.3) (`Sources/CellBase/Skeleton/SkeletonDescription.swift`). De er **ikke normativt beskrevet ennå** i denne spesifikasjonen. Inntil de er det, er den beskrivende teksten i Book kapittel 12 (`CellProtocolDocuments/Book/12_Skeleton_Spec.md`) og Swift-modellen gjeldende referanse. De fylles inn i senere runder, med fixtures, etter regelen i 1.6.

| Element | Status |
|---|---|
| List | bare `scrollTargetKeypath` og radenes `scrollIDKeypath` er normativt (10) |
| Tree | ikke normativt beskrevet ennå |
| ComponentSurface | bare `variant` er normativt (17) |
| Object | ikke normativt beskrevet ennå |
| Spacer | ikke normativt beskrevet ennå |
| Image | ikke normativt beskrevet ennå |
| Text | bare `format` er normativt (14) |
| AttachmentField | ikke normativt beskrevet ennå |
| FileUpload | ikke normativt beskrevet ennå |
| TextField | bare `inputMode` er normativt (12) |
| TextArea | bare `inputMode` er normativt (12) |
| HStack | ikke normativt beskrevet ennå |
| VStack | ikke normativt beskrevet ennå |
| Reference | ikke normativt beskrevet ennå |
| Button | ikke normativt beskrevet ennå |
| Divider | ikke normativt beskrevet ennå |
| ScrollView | bare `scrollTargetKeypath` er normativt (10) |
| Section | ikke normativt beskrevet ennå |
| Tabs | ikke normativt beskrevet ennå |
| NavigationBar | ikke normativt beskrevet ennå |
| ZStack | ikke normativt beskrevet ennå |
| Grid | ikke normativt beskrevet ennå |
| Toggle | ikke normativt beskrevet ennå |
| Picker | normativt (2.7 og 8) |
| Visualization | `kind: "chart"` med `yMin`/`yMax` (4), `kind: "calendar"` (9) og `kind: "progress"` (16) er normativt; resten ikke ennå |
| Audio | ikke normativt beskrevet ennå |
| AudioQueue | ikke normativt beskrevet ennå |
| Unsupported | regelen for visning er normativ (1.3); feltene er ikke beskrevet ennå |
| TimeInput | normativt (avsnitt 2) |
| DateInput | normativt (avsnitt 3) |
| Stepper | normativt (avsnitt 11) |
| Video | normativt (avsnitt 15) |

## 7. Implementeringsstatus per renderer (ikke normativt)

| Renderer | TimeInput/DateInput 1.0 | 1.1: Picker `kind`, keypath-grenser, `timeZone` | Fast y-akse med minstehøyde |
|---|---|---|---|
| Swift CellBase (logikk) | ja, fixtures | ja, fixtures | ja, fixtures |
| SwiftUI CellApple | ja, ikke GUI-verifisert | ja, ikke GUI-verifisert; brukerens sone er enhetens sone (profilsonen er ikke koblet inn ennå) | ja, ikke GUI-verifisert |
| Web (CellScaffold `skeleton-runtime.js`) | nei | nei | nei |
| Kotlin | ja, fixtures | ja, fixtures og Compose, ikke prøvd på enhet; brukerens sone er enhetens sone; manglende nøkkel blir `null` etter første lesing (avvik fra 2.4a) | ja, fixtures og Compose; akseverdier tegnes ikke (KAN) |

Kotlin-statusen er Vegars egen melding (sekvens 71, 7. desember 2026). Vi har ikke kjørt den.

Ingen renderer har noe av 1.2 ennå. 1.3 (avsnitt 14–17) er implementert i Swift CellBase (regler og fixtures), SwiftUI CellApple og web; Kotlin har det ikke ennå. Kjent avvik i SwiftUI: tekstspor fra `captionsURL` (15) vises ikke, fordi AVKit ikke tar et separat WebVTT-spor uten egen sammenfletting; web viser dem. Avsnitt 8–13 beskriver i flere tilfeller dagens oppførsel i Swift eller web, og der de to er uenige, står det i teksten.

Web-rendereren avviser i dag rå ukjente elementnavn i validatoren før tegning. Den er derfor ikke i samsvar med 1.3 før det er rettet.

## 8. Picker: liste og segmentert valg (normativt, ny i 1.2)

Gjelder `Picker` uten `kind` (2.7). Med `kind` gjelder avsnitt 2 og 3, og feltene her er ukjente felt.

### 8.1 Felt

| Felt | Type | Påkrevd | Standard | Betydning |
|---|---|---|---|---|
| `id` | UUID-streng | nei | ny | Identitet i treet. |
| `label` | streng | nei | ingen | Synlig ledetekst og gruppenavn. |
| `placeholder` | streng | nei | rendererens egen tekst | Teksten for «ingen valgt». |
| `elements` | liste | nei | `[]` | Valgene, når `keypath` mangler. Hvert valg kan være streng, tall, bool eller objekt. |
| `keypath` | streng | nei | ingen | Leser listen med valg. Vinner over `elements`. |
| `optionLabelKeypath` | streng | nei | ingen | Keypath inne i et valg som gir etiketten. |
| `selectionValueKeypath` | streng | for `item_id` | ingen | Keypath inne i et valg som gir verdien som sendes og sammenlignes. |
| `selectionStateKeypath` | streng | nei | ingen | Leser gjeldende valg (8.4). |
| `selectionActionKeypath` | streng | nei | ingen | Der et valg sendes (8.3). |
| `selectionPayloadMode` | `"item"` \| `"item_id"` | nei | `"item"` | Hva `selected` inneholder: hele valget eller verdien fra `selectionValueKeypath`. |
| `allowsEmptySelection` | bool | nei | `true` | Om valget kan fjernes. |
| `presentationStyle` | streng (1.4a) | nei | `"menu"` | `"menu"` eller `"segmented"`. Ny i 1.2. |
| `minimumLabel` | streng | nei | ingen | Tekst ved første valg, bare med `"segmented"`. Ny i 1.2. |
| `maximumLabel` | streng | nei | ingen | Tekst ved siste valg, bare med `"segmented"`. Ny i 1.2. |
| `modifiers` | objekt | nei | ingen | Vanlige modifikatorer. |

`selectionPayloadMode` er en eksisterende lukket verdi: `"item_id"` uten `selectionValueKeypath` er en dekodingsfeil og gir Unsupported (1.3). `"selected_items"` og `"selected_ids"` gjelder flervalg i `List` og er ikke definert for Picker.

### 8.2 Etiketter

Etiketten for et valg er, i denne rekkefølgen:

1. verdien på `optionLabelKeypath` i valget, om den finnes og er streng, tall eller bool,
2. strengen selv, eller tallet eller bool-verdien skrevet som tekst (`1` gir `"1"`),
3. for et objekt: første av `title`, `name`, `label` og `id` som er streng eller tall.

Uten noen av dem velger rendereren en egen tekst. Fixturene sjekker etikettene som `fields.optionLabels`.

### 8.3 Valg og nyttelast

Et valg sendes som en konvolutt, både i Swift og i web i dag:

```json
{"selectionMode": "single", "trigger": "select", "selectedIndex": 2, "selected": 3}
```

- `selectedIndex` er plassen i listen med valg. `selected` er hele valget (`"item"`) eller verdien på `selectionValueKeypath` (`"item_id"`).
- Fjernet valg sendes som `{"selectionMode": "single", "trigger": "deselect", "selectedIndex": null, "selected": null}`. Null SKAL overleve skrivebanen (2.5).
- **Mål (beslutning F):** konvolutten SKAL sendes nøyaktig én gang, til `selectionActionKeypath`, eller til `selectionStateKeypath` når `selectionActionKeypath` mangler. Uten noen av dem sendes ingenting. Fixturene kaller målet `confirmTarget`.
- Ett brukervalg gir høyst én sending. Å åpne menyen, bla eller avbryte sender ingenting.

Med `presentationStyle: "menu"` (standard):

| Handling | Når | Sendes |
|---|---|---|
| velger et annet valg | alltid | `select` med det nye valget |
| velger samme valg igjen | alltid | ingenting |
| velger «ingen valgt» | `allowsEmptySelection: true` og noe er valgt | `deselect` |
| «ingen valgt» | `allowsEmptySelection: false` | finnes ikke som valg |

Med `presentationStyle: "segmented"`:

- Alle valg vises samtidig, i rekkefølgen i listen. Passer de ikke i bredden, SKAL de brytes på flere linjer. De SKAL IKKE kuttes.
- Trykk på et valg som ikke er valgt, sender `select`.
- Trykk på det valgte segmentet sender `deselect` når `allowsEmptySelection` er `true`, ellers ingenting.
- `minimumLabel` og `maximumLabel` vises ved første og siste valg når det er minst to valg. Ellers ignoreres de.
- Gruppen SKAL kunne leses som en radiogruppe med `label` som navn. Hvert valg leses med posisjon («3 av 5») og om det er valgt. Endetekstene leses sammen med første og siste valg.

En renderer som ikke kjenner `"segmented"`, viser menyen (1.4a). Det er strukturell kompatibilitet: samme nyttelast, annen form.

Uten valg vises ingenting å velge, og ingenting kan sendes.

### 8.4 Gjeldende valg

Rendereren leser `selectionStateKeypath` og finner valgt plass slik:

| Lest verdi | Tilstand | Valgt plass |
|---|---|---|
| nøkkelen mangler | `notLoaded` | ingen; vises som ikke lastet (2.4a) |
| JSON `null` | `empty` | ingen |
| objekt med heltall `selectedIndex` | `selected` eller `unmatched` | den plassen, om den finnes |
| objekt med `selected` (uten heltall `selectedIndex`) | som for verdien i `selected` | |
| annen verdi | `selected` eller `unmatched` | første valg der verdien er lik (med `"item_id"`: lik verdien på `selectionValueKeypath`) |

En konvolutt med `deselect` gir altså `empty`. `unmatched` betyr at verdien ikke finnes blant valgene. Det vises som ingen valgt, og BØR gi diagnostikk.

**Beslutning G:** rendereren SKAL IKKE vise et valg som ikke er lest fra tilstanden eller sendt. Med `allowsEmptySelection: false` og tilstand `empty` vises ingen valgt verdi, og «ingen valgt» er ikke et valg brukeren kan ta.

Swift godtar i dag bare konvolutten. Web godtar også en bar verdi. Tabellen følger web.

## 9. Visualization calendar (normativt, ny i 1.2)

Gjelder `Visualization` med `kind: "calendar"`.

### 9.1 Felt i `spec`

| Felt | Type | Standard | Betydning |
|---|---|---|---|
| `view` | streng | `"agenda"` | `"day"`, `"week"`, `"month"` eller `"agenda"`. Avsnittet beskriver `"day"` normativt. De andre vises som liste. |
| `timezone` | IANA-navn | brukerens sone (2.8, beslutning K) | Sonen innslagene vises i. Ukjent navn gir brukerens sone og diagnostikk `invalidTimezone`. |
| `range.startAt`, `range.endAt` | `yyyy-MM-dd` | ingen | Perioden. Med `view: "day"` er `range.startAt` dagen som vises. |
| `occurrences` | liste | `[]` | Innslagene (9.2). |
| `display.title` | streng | rendererens egen tekst | Overskrift. |
| `display.emptyMessage` | streng | rendererens egen tekst | Vises uten innslag. |
| `display.layout` | streng (1.4a) | liste | `"timeAxis"` gir tidsakse (9.4). Alt annet gir liste. |
| `display.dayStartHour` | heltall 0–23 | `0` | Aksens start i hele timer. |
| `display.dayEndHour` | heltall 1–24 | `24` | Aksens slutt. Må være større enn start. Ugyldige timer gir 0–24 og diagnostikk `invalidDayHours`. Over 24 er ugyldig i denne versjonen (beslutning B). |
| `display.slotMinutes` | heltall som går opp i 60 | `30` | Lengden på en luke i rutenettet. Styrer ikke lengden på et innslag uten slutt (9.4). Ugyldig verdi gir 30 og diagnostikk `invalidSlotMinutes`. |

**Beslutning K:** standardsonen er brukerens sone. Swift og web bruker i dag `UTC`. For en flate uten `timezone` endrer det hva som vises.

### 9.2 Innslag

| Felt | Type | Påkrevd | Betydning |
|---|---|---|---|
| `id` | streng | nei | Identitet. Standard `occurrence-<plass>`. |
| `title` | streng | nei | Tekst. Standard er rendererens egen tekst. |
| `startAt` | RFC 3339 med forskyvning, eller `yyyy-MM-dd` | **ja** | Start. Bare dato betyr heldag. |
| `endAt` | RFC 3339 med forskyvning | nei | Slutt, eksklusiv. Uten `endAt` varer innslaget ut den viste dagen (9.4). |
| `isAllDay` | bool | nei | Heldag uansett klokkeslett. |

- Innslag uten `startAt` tegnes ikke.
- `startAt` uten forskyvning (`2026-11-29T07:00:00`) er ugyldig: innslaget tegnes ikke, med diagnostikk `invalidOccurrence`.
- `endAt` som ikke er etter `startAt`, behandles som manglende, med diagnostikk `endNotAfterStart`. Innslaget varer da ut dagen (9.4).
- Andre felt i innslaget ignoreres av rendereren, men sendes med i nyttelasten (9.5).
- Swift og web leser i dag også `items`, `fallback.items`, `item.time.startAt` og flere alias. De er eldre skrivemåter og KAN leses, men er ikke en del av kontrakten.

### 9.3 Rekkefølge

Innslag vises sortert etter start, så slutt synkende, så plass i `occurrences`. **Beslutning H:** `index` i nyttelasten er plassen i `spec.occurrences`, ikke plassen i den sorterte visningen.

### 9.4 Tidsakse: `display.layout: "timeAxis"`

Gjelder `view: "day"`. Tider regnes som minutter fra midnatt i visningssonen, etter veggklokken.

**Akse.** Aksen går fra `dayStartHour·60` til `dayEndHour·60`. Et innslag som starter før, utvider aksen ned til hel time. Et innslag som slutter etter, utvider den opp til hel time. Aksen går aldri utenfor 0–1440.

**Innslag på dagen.** Et innslag vises når det overlapper dagen. Det klippes ved midnatt:
- Starter det dagen før, starter blokken på 0 med `continues: "before"`.
- Slutter det dagen etter, slutter blokken på 1440 med `continues: "after"`.
Fortsettelse SKAL merkes synlig.

**Heldag.** Innslag med `isAllDay: true` eller bare dato vises i en egen rad over aksen, i kilderekkefølge. De er ikke blokker.

**Høyde.** Blokken går fra startminutt til sluttminutt.

**Uten slutt** (Kjetil 9. desember 2026, erstatter «én luke»): Uten `endAt` varer innslaget til slutten av den viste dagen (24:00 i dagens sone). Starter det før dagen, dekker det hele dagen. Det er ikke et heldagsinnslag og vises ikke i heldagsraden. Slutten er 24:00 også på dager med sommertidsovergang (23 eller 25 timer), siden aksen er veggklokke (`endMinute` 1440). Blokken merkes ikke med `continues: "after"`, siden innslaget ikke fortsetter. Aksen utvides opp til 24:00 etter regelen over. `slotMinutes` styrer ikke lengden.

Det legges ikke på noen minstehøyde som endrer tidsbildet. Treffområdet KAN være større enn blokken, og BØR være minst 44 pt (Apple) eller 48 dp (Android).

**Sommertid.** Aksen viser veggklokketimer.
- En time som ikke finnes (vår), merkes som ikke-eksisterende (`nonexistentRanges` i fixturene). Den kan ikke trykkes på.
- Et innslag som krysser den, tegnes etter veggklokke, slik at blokken blir høyere enn varigheten.
- En time som finnes to ganger (høst), vises én gang.

**Overlapp.**
1. Gå gjennom innslagene i rekkefølgen fra 9.3. Legg hvert i første kolonne der forrige innslags slutt er mindre enn eller lik dette innslagets start. Finnes ingen slik kolonne, lag en ny.
2. En gruppe er innslag som henger sammen gjennom overlapp. Alle i gruppen får samme kolonnetall: gruppens største kolonneindeks pluss 1.
3. Innslag som bare tangerer (slutt lik start), overlapper ikke.

**Tilgjengelighet.**
- Samme innhold SKAL også kunne leses som liste i tidsrekkefølge («07.00 til 07.30, Sykling»).
- Tomme luker er knapper («13.00, legg til»).
- Rendereren lokaliserer akseetiketter. Tekster som «legg til» BØR kunne overstyres i `display`.

### 9.5 Trykk og nyttelast

Med `actionKeypath` sender trykk på et innslag, både i liste og på akse:

```json
{"trigger": "visualization", "visualizationKind": "calendar", "interaction": "occurrence",
 "index": 1, "item": {…}, "occurrence": {…}, "id": "e1", "label": "Sykling"}
```

`item` og `occurrence` er innslaget slik det sto i `occurrences`. `label` er `title`. Har innslaget feltet `value`, sendes det også som `value`.

Trykk på en tom luke på tidsaksen sender:

```json
{"trigger": "visualization", "visualizationKind": "calendar", "interaction": "slot",
 "startAt": "2026-11-29T13:00:00+01:00", "endAt": "2026-11-29T13:30:00+01:00"}
```

- `startAt` er lukens start i visningssonen med forskyvning.
- `endAt` er start pluss `slotMinutes`.
- En luke som er helt dekket av et innslag, er ikke tom: trykk der gir innslagets nyttelast.
- En luke i en time som ikke finnes, sender ingenting og gir diagnostikk `nonexistentLocalTime`.

En renderer uten `timeAxis` har ingen tomme luker. Flater som bruker luker, SKAL derfor også ha en vanlig «legg til»-knapp.

## 10. Rulle til et mål (normativt, ny i 1.2)

### 10.1 Felt

| Felt | Sitter på | Type | Betydning |
|---|---|---|---|
| `scrollTargetKeypath` | `ScrollView`, `List` | streng | Keypath som gir målets navn. |
| `modifiers.scrollID` | alle elementer | streng | Fast navn på elementet som mål. |
| `modifiers.scrollIDKeypath` | rader i `List` | streng | Keypath i radens data som gir navnet. Vinner over `scrollID`. |

Navnene er valgt for ikke å kollidere med `presentation.anchorRole` og `anchorKeypath`, som betyr noe annet (beslutning C).

### 10.2 Regler

- Verdien på `scrollTargetKeypath` er en streng. Manglende nøkkel eller `null` gir ingen rulling og ingen diagnostikk. En annen JSON-type gir ingen rulling og diagnostikk `invalidScrollTarget`.
- Målet er det første elementet, dybde først i dokumentrekkefølge innenfor samme `ScrollView`, eller den første raden i `List`, med samme navn. Finnes ingen, rulles det ikke, og diagnostikken er `targetNotFound`.
- Rulling skjer når `ScrollView`/`List` vises, også når den vises på nytt etter en tur til en annen fane. En posisjon rendereren allerede husker, går foran, og da rulles det ikke. En senere endring av verdien ruller ikke.
- Målet SKAL bli synlig og BØR legges ved øvre kant.
- Rullingen flytter ikke fokus. Den skjer uten animasjon når systemet ber om redusert bevegelse.
- Cellen varsles ikke om at det er rullet.

Eldre renderere ignorerer feltene, og listen starter øverst.

## 11. Stepper (normativt, ny i 1.2, lav prioritet)

### 11.1 Felt

| Felt | Type | Påkrevd | Standard | Betydning |
|---|---|---|---|---|
| `id` | UUID-streng | nei | ny | Som for TimeInput. |
| `label` | streng | nei | ingen | Ledetekst. |
| `keypath` | streng | **ja** | – | Leser verdien. |
| `actionKeypath` | streng | nei | `keypath` | Der ny verdi skrives. |
| `min` | JSON-tall | nei | ingen | Nedre grense, inklusiv. |
| `max` | JSON-tall | nei | ingen | Øvre grense, inklusiv. |
| `step` | JSON-tall | nei | `1` | Stegstørrelse. |
| `unit` | streng | nei | ingen | Vises og leses etter tallet. |
| `modifiers` | objekt | nei | ingen | Vanlige modifikatorer. |

Feil JSON-type på `min`, `max` eller `step` gir Unsupported (1.3). Konfigurasjonsfeil, med synlig feil og sperret endring:
- `invalidStep`: `step` er ikke større enn 0,
- `minGreaterThanMax`.

### 11.2 Regler

- Verdien er et JSON-tall. Tom verdi er JSON `null`. Det finnes ingen tømming i denne versjonen.
- Rutenettet er `min + k·step` for heltall *k ≥ 0*. Uten `min` er det `k·step` for alle heltall *k*. Gyldige verdier ligger på rutenettet og innenfor grensene.
- Regning SKAL skje i desimal, slik at 0,2 + 0,1 gir 0,3. Verdien sendes i kortest JSON-skrivemåte (`1`, ikke `1.0`). Fixturene sammenligner `payloadText` som tekst.
- Hvert trykk på øk eller reduser sender nøyaktig én verdi. Det er ingen egen bekreftelse.
- Fra en gyldig verdi går øk til verdi + `step` og reduser til verdi − `step`. Havner resultatet utenfor grensene, er knappen deaktivert og ingenting sendes (`atBound`).
- Fra tom verdi, eller fra en verdi som ikke er et tall, sender begge knappene startverdien. Startverdien er `min`, eller 0 klemt inn i `max`.
- Fra en verdi utenfor rutenettet eller utenfor grensene går øk til nærmeste rutenettverdi som er større, og reduser til nærmeste som er mindre. Begge klemmes til grensene.
- Er kildeverdien ikke lastet (2.4a), sendes ingenting (`notLoaded`).
- Elementet leses som ett justerbart element («Varighet, 30 minutter») med handlingene øk og reduser.

Eldre renderere viser Unsupported.

## 12. `inputMode` på TextField og TextArea (normativt for feltet, ny i 1.2)

- `inputMode` er en streng (1.4a) med standard `"text"`. Kjente verdier, som HTML `inputmode`: `text`, `decimal`, `numeric`, `tel`, `email`, `url`.
- Ukjent verdi eller feil JSON-type gir `"text"`. Elementet blir ikke ugyldig.
- Feltet er et hint til tastaturet, ikke validering. Rendereren avviser ingen tegn og normaliserer ikke teksten, heller ikke desimalkomma.
- Feltet gjelder ikke passordfelt. Dato og tid hører til TimeInput og DateInput.

Resten av TextField og TextArea er ikke normativt beskrevet ennå (6).

## 13. Melding som lukker seg selv: `autoDismissSeconds` (normativt, ny i 1.2)

`modifiers.presentation.autoDismissSeconds` er et JSON-tall større enn 0, i sekunder. Feltet gjelder bare `kind: "overlay"` og ignoreres for andre verdier av `kind`.

- Et tall som ikke er større enn 0, eller feil type, ignoreres med diagnostikk `invalidAutoDismiss`.
- Uten `closeActionKeypath` ignoreres feltet med diagnostikk `missingCloseAction`. Rendereren skjuler aldri elementet selv. Hva som vises, bestemmer fortsatt cellen.
- Fristen starter når elementet blir synlig, og starter på nytt hver gang det vises igjen.
- Fristen står stille mens elementet har fokus eller pekeren er over det.
- Når fristen går ut, sendes nøyaktig én nyttelast per visning til `closeActionKeypath`, med samme form som annen lukking i web og med `reason: "timeout"`:
  `{"source": "skeleton.presentation", "reason": "timeout", "path": …, "kind": "overlay"}`.
- Er et hjelpemiddel som skjermleser aktivt, gjelder ingen frist. Meldingen annonseres høflig uten å ta fokus.
- En handling som angre SKAL også finnes et annet sted enn i meldingen.

Forutsetning: SwiftUI har i dag ingen `presentation`-overlegg og ingen lukkehandling. Feltet kan derfor ikke oppfylles i Swift før `presentation` er implementert der.

## 14. Tekstformat: `format` på Text (normativt for feltet, ny i 1.3)

### 14.1 Felt

| Felt | Type | Standard | Betydning |
|---|---|---|---|
| `format` | streng (1.4a) | `"plain"` | `"plain"` viser teksten uten tolkning, som før 1.3. `"markdown"` tolker teksten etter 14.2–14.4. Ukjent verdi eller feil JSON-type gir `"plain"`. |

- Feltet gjelder teksten elementet viser, enten den kommer fra `text` eller fra `keypath`.
- Med `"markdown"` SKAL rendereren bruke tolkningen i dette avsnittet, også når vertsappen har en egen formatering (for eksempel `formatText` i web). Vertens formatering gjelder bare `"plain"`.
- HTML i teksten SKAL IKKE tolkes. `<b>` vises som de fire tegnene `<b>`.
- Resten av Text er ikke normativt beskrevet ennå (6).

### 14.2 Blokker

Teksten deles i linjer etter at `\r\n` og `\r` er gjort om til `\n`. Linjene leses ovenfra, og hver linje hører til nøyaktig én blokk. Regel 1 vinner over 2, og så videre.

1. **Kodeblokk.** En linje som, med innrykk fjernet, starter med tre baktegn (`` ``` ``), åpner en kodeblokk. Resten av linjen, trimmet, er `language` (tom gir `null`). Linjene etter tas med uendret til en linje som, trimmet, er nøyaktig `` ``` ``. Mangler den, varer blokken ut teksten. Innholdet tolkes ikke. Linjene samles med `\n`.
2. **Tom linje** (bare mellomrom og tabulator) avslutter avsnitt, liste, sitat og tabell.
3. **Overskrift.** `#`, `##` eller `###` fulgt av mellomrom gir overskrift på nivå 1, 2 eller 3. Teksten er resten av linjen, trimmet. Fire eller flere `#` er vanlig tekst.
4. **Punktliste.** En linje som, med innrykk fjernet, starter med `- ` eller `* `, er et punkt. Påfølgende punkt hører til samme liste. Innrykk gir ikke underlister.
5. **Nummerert liste.** En linje som, med innrykk fjernet, starter med 1–9 sifre fulgt av `.` eller `)` og mellomrom, er et punkt. Listens `start` er tallet i første punkt. Rendereren nummererer videre fra `start`, uavhengig av tallene i de neste punktene.
6. **Sitat.** En linje som starter med `>`, med eller uten mellomrom etter, er en sitatlinje. Påfølgende sitatlinjer blir ett sitat, samlet med `\n`. Sitatet har bare løpetekst, ikke blokker.
7. **Tabell.** En linje med `|` som følges av en skillelinje, starter en tabell. En skillelinje består bare av celler med minst én `-`, eventuelt `:` i endene, adskilt av `|`. Første linje er overskriften. Påfølgende linjer med `|` er rader. Celler deles på `|`, trimmes, og en `|` først eller sist på linjen fjernes. En rad med færre celler enn overskriften fylles med tomme celler. Celler utover overskriften droppes. Justering med `:` ignoreres.
8. **Avsnitt.** Alt annet. Påfølgende linjer blir ett avsnitt, samlet med `\n` (hardt linjeskift). En linje som starter en annen blokk, avslutter avsnittet.

Overskrift, liste, sitat og tabell avslutter også et avsnitt eller en annen blokk de følger direkte etter.

### 14.3 Løpetekst

Overskrifter, listepunkter, sitater, tabellceller og avsnitt har løpetekst. Løpeteksten er en liste av biter. Hver bit har `text` og eventuelt `strong`, `emphasis`, `code` (sanne) og `href`.

Teksten leses fra venstre:

- `\` foran et av tegnene `` \ ` * _ [ ] ( ) # - > | ! `` gir tegnet som vanlig tekst.
- `` `kode` `` gir en bit med `code`. Innholdet tolkes ikke. Uten lukkende baktegn er baktegnet vanlig tekst.
- `**tekst**` gir `strong`. `*tekst*` og `_tekst_` gir `emphasis`. Åpningen SKAL følges av et tegn som ikke er mellomrom, og lukkingen SKAL ha et tegn som ikke er mellomrom foran seg. Lukkingen er den nærmeste som passer. `_` åpner bare når tegnet foran ikke er bokstav eller siffer, og lukker bare når tegnet etter ikke er bokstav eller siffer (`snake_case_navn` er vanlig tekst). En enkel `*` er ikke en del av `**`. Står lukkingen av `**` i en rekke på tre `*`, er det de to siste som lukker. Uten lukking er tegnene vanlig tekst. Innholdet tolkes videre, slik at `**fet og *kursiv***` gir begge.
- `[etikett](adresse)` er en lenke når adressen ikke har mellomrom. Etiketten tolkes videre, uten lenker. Adressen trimmes. Er skjemaet `http`, `https` eller `mailto` (store og små bokstaver likt), får etikettens biter `href`. Ellers vises bare etiketten, uten `href`. Passer ikke mønsteret, er `[` vanlig tekst.
- Nabobiter med like egenskaper slås sammen. Tomme biter fjernes.

### 14.4 Tegning

- Overskriftsnivå 1–3 BØR tegnes tydelig større eller tyngre enn avsnitt, og nivå 1 størst.
- Punktlister tegnes med punkttegn, nummererte lister med tall fra `start`.
- Kodeblokk og `code` tegnes med fast bredde. Kodeblokken bryter ikke linjer; den ruller sideveis eller bryter etter rendererens valg, men SKAL vise hele innholdet.
- En lenke åpnes som navigasjon ut av flaten, aldri som en handling på cellen. Rendereren BØR vise adressen før en ekstern side åpnes, slik plattformen gjør.
- Tabeller tegnes med overskriftsrad. Er de for brede, ruller de sideveis.
- Skjermleseren leser overskrift som overskrift, liste som liste og lenke som lenke.

## 15. Video (normativt, ny i 1.3)

### 15.1 Felt

| Felt | Type | Påkrevd | Standard | Betydning |
|---|---|---|---|---|
| `id` | UUID-streng | nei | ny | Som for TimeInput (1.4). |
| `url` | streng | nei* | ingen | Adressen til videoen. |
| `urlKeypath` | streng | nei* | ingen | Leser adressen. Vinner over `url` når verdien er lastet. |
| `posterURL` | streng | nei | ingen | Stillbilde før avspilling. |
| `posterKeypath` | streng | nei | ingen | Leser stillbildet. Vinner over `posterURL`. |
| `captionsURL` | streng | nei | ingen | Teksting (WebVTT). |
| `captionsKeypath` | streng | nei | ingen | Leser tekstingen. Vinner over `captionsURL`. |
| `captionsLanguage` | streng | nei | ingen | BCP 47-kode for tekstingen. |
| `alt` | streng | nei | ingen | Beskrivelse for skjermleser. |
| `altKeypath` | streng | nei | ingen | Leser beskrivelsen. Vinner over `alt`. |
| `title` | streng | nei | ingen | Vises under videoen. |
| `modifiers` | objekt | nei | ingen | Vanlige modifikatorer. |

\* Minst én av `url` og `urlKeypath` SKAL finnes. Mangler begge, eller har et felt feil JSON-type, er elementet Unsupported (1.3).

### 15.2 Adressen

Den virksomme adressen bestemmes slik (fixturetype `videoSource`):

1. Med `urlKeypath`: mangler verdien, er tilstanden `notLoaded`, også når `url` finnes. En lesefeil gir også `notLoaded` (2.4a). En verdi som ikke er en streng, gir `invalid` med grunn `invalidURL`.
2. Uten `urlKeypath` brukes `url`.
3. Adressen trimmes. Den SKAL være en absolutt adresse med skjema `http` eller `https`. Et annet skjema gir `invalid` med grunn `unsupportedScheme`. Noe som ikke kan leses som absolutt adresse, gir `invalid` med grunn `invalidURL`.
4. Ellers er tilstanden `ready` med den trimmede adressen.

Stillbilde og teksting følger samme regel. Et ugyldig stillbilde eller en ugyldig teksting vises ikke, men gjør ikke videoen ugyldig.

### 15.3 Regler

- `ready`: rendereren viser en avspiller med kontroller. Avspillingen SKAL IKKE starte av seg selv, SKAL IKKE gå i løkke, og lyden SKAL IKKE slås av av rendereren.
- `notLoaded`: rendereren viser en plassholder med samme størrelse som avspilleren, uten avspiller.
- `invalid`: rendereren viser en synlig feil («Videoen kan ikke vises») og ingen avspiller.
- Teksting vises når den finnes, og brukeren kan slå den av og på.
- Avspilling sender ingenting til cellen i denne versjonen.

Eldre renderere viser Unsupported.

## 16. Visualization progress: framdrift og status (normativt, ny i 1.3)

Gjelder `Visualization` med `kind: "progress"`. Elementet viser framdriften cellen rapporterer. Rendereren SKAL IKKE avlede status selv. At et mål er nådd, avgjøres av cellen (for eksempel et reaktivt mønster som lytter på hendelser), ikke av rendereren og ikke av 100 %.

### 16.1 Kilde

Verdien leses fra `keypath`. Uten `keypath` er `spec` verdien. Et JSON-tall er det samme som `{"value": tall}`.

| Felt | Type | Betydning |
|---|---|---|
| `value` | JSON-tall | Andel fra 0 til 1. |
| `status` | streng (1.4a) | `"unknown"` (standard), `"inProgress"`, `"reached"`, `"blocked"` eller `"waiting"`. |
| `label` | streng | Hva framdriften gjelder, for eksempel formålets navn. |
| `statusText` | streng | Cellens forklaring, for eksempel hva som avgjorde statusen. |
| `steps` | liste | Trinn, hvert med `label` (streng) og `state` (streng, 1.4a): `"done"`, `"active"`, `"pending"` (standard), `"blocked"` eller `"waiting"`. |

### 16.2 Regler (fixturetype `progress`)

- Mangler verdien (2.4a), er tilstanden `notLoaded`. Rendereren viser «Ikke lastet» og ingen stolpe. Den SKAL IKKE vise 0 %.
- En verdi som verken er objekt eller tall, gir `invalid` med diagnostikk `invalidSource`. Rendereren viser en synlig feil.
- Ellers er tilstanden `ready`:
  - `fraction`: `value` klemt til [0, 1], med diagnostikk `valueClamped` når den lå utenfor. Et `value` som ikke er tall eller `null`, ignoreres med diagnostikk `invalidValue`. Uten brukbart `value` og med minst ett gyldig trinn er `fraction` antall `done` delt på antall trinn. Ellers er `fraction` `null`, og stolpen er ubestemt.
  - `percent`: `fraction · 100` rundet halvt opp til heltall (beregnet som ⌊fraction · 100 + 0,5 + 10⁻⁹⌋, så 0,145 gir 15), eller `null`.
  - `status`: ukjent verdi eller feil type gir `"unknown"` med diagnostikk `unknownStatus`.
  - `label` og `statusText`: strenger, ellers `null`.
  - `steps`: et trinn som ikke er objekt eller mangler `label` som streng, droppes med diagnostikk `invalidStep`. Ukjent `state` gir `"pending"` med diagnostikk `unknownStepState`.
- Diagnostikken listes i denne rekkefølgen: `invalidValue`, `valueClamped`, `unknownStatus`, så trinnenes koder i trinnrekkefølge.

### 16.3 Tegning

- Rekkefølge: `label`, stolpen med prosent (eller ubestemt stolpe), statusmerke, `statusText`, trinnene.
- Statusmerket har tekst, ikke bare farge: «Ukjent», «I gang», «Nådd», «Blokkert», «Venter».
- Trinnene tegnes som liste med et merke per tilstand og tilstanden i tekst for skjermleser.
- Skjermleseren leser stolpen som framdriftsindikator med prosent, eller som ubestemt.
- Elementet sender ingenting.

## 17. ComponentSurface `variant` (normativt for feltet, ny i 1.3)

| Verdi | Betydning |
|---|---|
| `"inline"` (standard) | Flaten tegnes i full høyde der den står. |
| `"compact"` | Flaten tegnes med høyst 240 enheter (punkter eller CSS-piksler) høyde. Er innholdet høyere, viser rendereren en kontroll «Vis mer» / «Vis mindre» som veksler lokalt mellom høyst 240 og full høyde. Kontrollen sender ingenting. Valget huskes per `instanceID` så lenge flaten er montert. |
| `"expanded"` | Flaten bruker hele tilgjengelige bredde og full høyde. |
| `"pinned"` | Som i dag i Swift (festet widget). Ikke normativt beskrevet ennå. |

- Fra 1.3 er `variant` valgfritt med standard `"inline"`, og en åpen verdi (1.4a): ukjent verdi eller feil JSON-type gir `"inline"`. Swift krevde før 1.3 feltet og avviste ukjente verdier; det er en oppmyking og endrer ikke betydningen av noen gyldig konfigurasjon.
- Resten av ComponentSurface er ikke normativt beskrevet ennå (6).

## 5.2 Fixtures for 1.3 (tillegg til avsnitt 5)

Fixturene for 1.3 ligger i undermappen `1.3-utkast/` og har `"spec": "skeleton-spec/1.3-utkast"`.

| `kind` | Inndata | `expect` |
|---|---|---|
| `decode` | som før | `fields` kan ha `format` (Text), `variant` (ComponentSurface) og Video-feltene. |
| `textFormat` | `text` | `blocks`: liste av blokker. Avsnitt og sitat `{"type", "inlines"}`, overskrift også `level`, `bulletList` `{"items": [inlines…]}`, `orderedList` også `start`, `code` `{"language", "text"}`, `table` `{"header": [inlines…], "rows": [[inlines…]…]}`. En bit er `{"text"}` med `strong`, `emphasis`, `code` bare når sanne og `href` bare når satt. |
| `videoSource` | `skeleton` (Video); `values` (som `context.values`; manglende nøkkel = ikke lastet) | `state` (`notLoaded`/`ready`/`invalid`), ved `ready` `url`, ved `invalid` `reason`. |
| `progress` | `skeleton` (Visualization `progress`); `source` (fraværende = ikke lastet) | `state`; ved `ready` `fraction`, `percent`, `status`, `label`, `statusText`, `steps` (`{label, state}`) og `diagnostics`; ved `invalid` `diagnostics`. |
