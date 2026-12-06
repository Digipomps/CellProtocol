# Skeleton-spesifikasjon

Versjon: `skeleton-spec/1.1-utkast` (4. desember 2026). Status: **utkast**. Normativ for avsnittene som er merket normative nedenfor. Resten er ikke beskrevet normativt ennå.

## Endringslogg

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

En renderer er i samsvar med `skeleton-spec/1.1-utkast` for et element når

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

### 2.5 Bekreftelse og payload

- Brukeren redigerer et utkast. Å åpne velgeren, rulle, skrive og avbryte SKAL IKKE sende noe.
- Bekreftelse er en eksplisitt handling (knapp eller tilsvarende). En vellykket bekreftelse SKAL sende **nøyaktig én** verdi til `actionKeypath`, eller til `keypath` når `actionKeypath` mangler. Verdien er strengen `"HH:mm"` (med `"user"`: et UTC-tidsstempel, 2.8), eller JSON `null` ved tømming.
- Når `actionKeypath` er oppgitt, SKAL rendereren IKKE i tillegg skrive til `keypath`. Cellen bak `actionKeypath` validerer og publiserer bekreftet tilstand, som rendereren så leser fra `keypath`.
- Tømming er bare tillatt når `allowsEmpty` er `true`. Ellers SKAL den avvises med `emptyNotAllowed`.
- Null SKAL overleve hele skrivebanen som en verdi. En renderer SKAL IKKE gjøre `null` om til «ingen payload».

### 2.6 Validering ved bekreftelse

Kandidaten valideres i denne rekkefølgen, og første feil gjelder:

1. konfigurasjonsfeil → `configuration`
2. en grense fra keypath er ikke lastet → `boundsNotLoaded` (2.3a)
3. tømming uten `allowsEmpty` → `emptyNotAllowed`
4. format → `invalidFormat`
5. under virksom min → `belowMin`
6. over virksom max → `aboveMax`
7. ikke på steg → `offStep`: minuttallet må være delelig med `minuteStep` (forankret på hel time, altså `minute % minuteStep == 0`).
8. bare med `timeZone: "user"`: klokkeslettet finnes ikke den dagen i brukerens sone (sommertid) → `nonexistentLocalTime` (2.8)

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

## 6. Elementer som ikke er normativt beskrevet ennå

Disse elementene finnes i Swift-modellen (`Sources/CellBase/Skeleton/SkeletonDescription.swift`). De er **ikke normativt beskrevet ennå** i denne spesifikasjonen. Inntil de er det, er den beskrivende teksten i Book kapittel 12 (`CellProtocolDocuments/Book/12_Skeleton_Spec.md`) og Swift-modellen gjeldende referanse. De fylles inn i senere runder, med fixtures, etter regelen i 1.6.

| Element | Status |
|---|---|
| List | ikke normativt beskrevet ennå |
| Tree | ikke normativt beskrevet ennå |
| ComponentSurface | ikke normativt beskrevet ennå |
| Object | ikke normativt beskrevet ennå |
| Spacer | ikke normativt beskrevet ennå |
| Image | ikke normativt beskrevet ennå |
| Text | ikke normativt beskrevet ennå |
| AttachmentField | ikke normativt beskrevet ennå |
| FileUpload | ikke normativt beskrevet ennå |
| TextField | ikke normativt beskrevet ennå |
| TextArea | ikke normativt beskrevet ennå |
| HStack | ikke normativt beskrevet ennå |
| VStack | ikke normativt beskrevet ennå |
| Reference | ikke normativt beskrevet ennå |
| Button | ikke normativt beskrevet ennå |
| Divider | ikke normativt beskrevet ennå |
| ScrollView | ikke normativt beskrevet ennå |
| Section | ikke normativt beskrevet ennå |
| Tabs | ikke normativt beskrevet ennå |
| NavigationBar | ikke normativt beskrevet ennå |
| ZStack | ikke normativt beskrevet ennå |
| Grid | ikke normativt beskrevet ennå |
| Toggle | ikke normativt beskrevet ennå |
| Picker | bare `kind: "time"`/`"date"` er normativt (2.7); listeoppførselen ikke ennå |
| Visualization | bare `kind: "chart"` med `yMin`/`yMax` er normativt (avsnitt 4); resten ikke ennå |
| Audio | ikke normativt beskrevet ennå |
| AudioQueue | ikke normativt beskrevet ennå |
| Unsupported | regelen for visning er normativ (1.3); feltene er ikke beskrevet ennå |
| TimeInput | normativt (avsnitt 2) |
| DateInput | normativt (avsnitt 3) |

## 7. Implementeringsstatus per renderer (ikke normativt)

| Renderer | TimeInput/DateInput 1.0 | 1.1: Picker `kind`, keypath-grenser, `timeZone` | Fast y-akse med minstehøyde |
|---|---|---|---|
| Swift CellBase (logikk) | ja, fixtures | ja, fixtures | ja, fixtures |
| SwiftUI CellApple | ja, ikke GUI-verifisert | ja, ikke GUI-verifisert; brukerens sone er enhetens sone (profilsonen er ikke koblet inn ennå) | ja, ikke GUI-verifisert |
| Web (CellScaffold `skeleton-runtime.js`) | nei | nei | nei |
| Kotlin | nei | nei | nei |

Web-rendereren avviser i dag rå ukjente elementnavn i validatoren før tegning. Den er derfor ikke i samsvar med 1.3 før det er rettet.
