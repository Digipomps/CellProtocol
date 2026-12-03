# Skeleton-spesifikasjon

Versjon: `skeleton-spec/1.0-utkast` (3. desember 2026). Status: **utkast**. Normativ for avsnittene som er merket normative nedenfor. Resten er ikke beskrevet normativt ennå.

Skeleton-definisjonen er fasit. Den sier hvilke elementer og felt som er støttet, og hvordan de skal tolkes, slik at alle renderere (SwiftUI, web, Kotlin og senere språk) tegner opp det samme. Når en renderer og denne spesifikasjonen er uenige, er det rendereren som har feil.

## 0. Nøkkelord

Ordene **SKAL**, **SKAL IKKE**, **BØR**, **BØR IKKE** og **KAN** har samme betydning som MUST, MUST NOT, SHOULD, SHOULD NOT og MAY i RFC 2119.

## 1. Rammeverk (normativt)

### 1.1 Hva samsvar betyr

En renderer er i samsvar med `skeleton-spec/1.0-utkast` for et element når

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

Lokalt klokkeslett med eksplisitt bekreftelse.

### 2.1 Felt

| Felt | Type | Påkrevd | Standard | Betydning |
|---|---|---|---|---|
| `id` | UUID-streng | nei | ny | Identitet i treet. |
| `label` | streng | nei | ingen | Synlig ledetekst. |
| `keypath` | streng | **ja** | – | Leser gjeldende verdi. |
| `actionKeypath` | streng | nei | `keypath` | Der bekreftelsen skrives. |
| `min` | `"HH:mm"` | nei | ingen | Tidligste tillatte verdi, inklusiv. |
| `max` | `"HH:mm"` | nei | ingen | Seneste tillatte verdi, inklusiv. |
| `allowsEmpty` | bool | nei | `false` | Om feltet kan tømmes til null. |
| `minuteStep` | heltall | nei | `1` | Minuttsteg, forankret på hel time. |
| `modifiers` | objekt | nei | ingen | Vanlige Skeleton-modifikatorer. |

`min` og `max` er bokstavelige verdier i kontraktformatet. Det finnes ingen `minKeypath`/`maxKeypath` i denne versjonen. Samme streng SKAL IKKE tolkes som både verdi og referanse.

### 2.2 Verdi

- Verdien er en streng på nøyaktig formen `HH:mm`: to sifre time `00`–`23`, kolon, to sifre minutt `00`–`59`. Ingen sekunder, ingen tidssone, ingen andre skrivemåter (`7:30`, `07:30:00`, `24:00` er ugyldige).
- Verdien er et lokalt klokkeslett. Rendereren SKAL IKKE konvertere til eller fra UTC eller noen annen tidssone. Lokalisering (12-timers visning, språk) gjelder bare visningen; det som leses og sendes er alltid `HH:mm`.
- Tom verdi er JSON `null`, aldri `""`. Tom streng er ugyldig format.

### 2.3 Konfigurasjonsfeil

Følgende er feil i Skeleton-definisjonen, ikke i brukerens verdi:

| Kode | Når |
|---|---|
| `invalidMin` | `min` er ikke gyldig `HH:mm`. |
| `invalidMax` | `max` er ikke gyldig `HH:mm`. |
| `minGreaterThanMax` | begge er gyldige og `min` er etter `max`. |
| `invalidMinuteStep` | `minuteStep` er ikke et positivt heltall som går opp i 60 (1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60). |

Ved konfigurasjonsfeil SKAL elementet vises med feilen synlig, og bekreftelse SKAL være sperret. Rendereren SKAL IKKE stille droppe grensene og fortsette.

`min`/`max` gjelder samme døgn. Et intervall over midnatt (for eksempel 22:00–06:00) er ikke støttet i denne versjonen og gir `minGreaterThanMax`.

Et `minuteStep` med feil JSON-type (for eksempel en streng) gjør at elementet ikke kan dekodes, og det vises som Unsupported (1.3).

### 2.4 Kildeverdi (det som leses fra `keypath`)

Rendereren SKAL skille mellom disse tilstandene:

| Tilstand | Kilde | Visning |
|---|---|---|
| `notLoaded` | nøkkelen mangler, eller verdien er ikke lastet ennå | ikke lastet; ikke det samme som tom |
| `empty` | JSON `null` | tom |
| `valid` | gyldig streng innenfor grenser og steg | verdien |
| `invalid` | alt annet (feil format, utenfor grense, utenfor steg, annen JSON-type) | verdien merket ugyldig, med grunn |

En ugyldig kildeverdi SKAL vises som ugyldig. Rendereren SKAL IKKE endre, runde av eller skrive den tilbake. `empty` er en tilstand, ikke en feil, også når `allowsEmpty` er `false`.

### 2.5 Bekreftelse og payload

- Brukeren redigerer et utkast. Å åpne velgeren, rulle, skrive og avbryte SKAL IKKE sende noe.
- Bekreftelse er en eksplisitt handling (knapp eller tilsvarende). En vellykket bekreftelse SKAL sende **nøyaktig én** verdi til `actionKeypath`, eller til `keypath` når `actionKeypath` mangler. Verdien er strengen `"HH:mm"`, eller JSON `null` ved tømming.
- Når `actionKeypath` er oppgitt, SKAL rendereren IKKE i tillegg skrive til `keypath`. Cellen bak `actionKeypath` validerer og publiserer bekreftet tilstand, som rendereren så leser fra `keypath`.
- Tømming er bare tillatt når `allowsEmpty` er `true`. Ellers SKAL den avvises med `emptyNotAllowed`.
- Null SKAL overleve hele skrivebanen som en verdi. En renderer SKAL IKKE gjøre `null` om til «ingen payload».

### 2.6 Validering ved bekreftelse

Kandidaten valideres i denne rekkefølgen, og første feil gjelder:

1. konfigurasjonsfeil → `configuration`
2. tømming uten `allowsEmpty` → `emptyNotAllowed`
3. format → `invalidFormat`
4. under `min` → `belowMin`
5. over `max` → `aboveMax`
6. ikke på steg → `offStep`: minuttallet må være delelig med `minuteStep` (forankret på hel time, altså `minute % minuteStep == 0`).

En avvist bekreftelse SKAL vise en forståelig feil og beholde utkastet. Rendereren SKAL IKKE runde av eller flytte verdien til nærmeste gyldige. Validering SKAL gjelde både valg i velger og manuell inntasting. Deaktiverte valg i en native velger er ikke nok alene.

Merknad til web: `<input type="time" step>` bruker sekunder og tillater avrunding i nettleseren. `step = minuteStep*60` alene oppfyller derfor ikke kravet; regelen over må i tillegg håndheves før sending.

## 3. DateInput (normativt)

Gregoriansk kalenderdato med eksplisitt bekreftelse. Alle regler i avsnitt 2 gjelder, med disse forskjellene:

- Felt: som TimeInput, men uten `minuteStep`. Et `minuteStep` på DateInput er et ukjent felt og SKAL ignoreres (1.4).
- Verdi: nøyaktig `yyyy-MM-dd`, fire sifre år `0001`–`9999`, to sifre måned og dag, og datoen SKAL finnes i den proleptiske gregorianske kalenderen (skuddår: delelig med 4, unntatt hundreår som ikke er delelig med 400). `2023-02-29`, `1900-02-29`, `0000-01-01`, `2026-1-3` og `2026-12-03T00:00` er ugyldige.
- Ingen tidssone og ingen UTC-konvertering. En dato er ikke et tidspunkt. Rendereren SKAL IKKE avlede datoen fra et tidspunkt i en tidssone.
- `min`/`max` er inklusive datoer i samme format. Feilkoder som i 2.3 (uten `invalidMinuteStep`).
- Valideringsrekkefølge som i 2.6 (uten steg).

To felt, en DateInput og en TimeInput, identifiserer ikke alene et tidspunkt. Varighet over sommertid krever en egen domenekontrakt med dato og sone; den er utenfor denne spesifikasjonen.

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
- Med fast akse SKAL det ikke legges til noen minimumshøyde som endrer stolpens kvantitative høyde (dagens 2 % på web og 10 punkter i Swift gjelder bare automatisk akse). En verdi lik grunnlinjen KAN vises med et separat nullmerke, og treffområdet KAN være større enn stolpen.

### 4.5 Linjer

- Punkter plasseres med samme normalisering som i 4.3. Et klippet punkt tegnes på kanten med merke.
- Et `suppressed` punkt bryter fortsatt linjen, som før.
- Et linjestykke der minst ett endepunkt er klippet, BØR tegnes slik at det ikke ser ut som en målt verdi langs kanten (for eksempel stiplet). Kunstige platåer ved kanten SKAL IKKE framstå som målinger.
- Ett enkelt datapunkt plasseres med samme regel.

### 4.6 Akseverdier

Med fast akse SKAL rendereren vise minst nedre (`yMin`) og øvre (`yMax`) akseverdi, og 0 når 0 ligger strengt inne i spennet. Det gjelder både stolpe og linje. Flere mellomverdier KAN vises når det er plass.

## 5. Samsvarsfixtures

Fixturene ligger i `Tests/CellBaseTests/Fixtures/SkeletonConformance/` i CellProtocol. Hver fil er JSON:

```json
{
  "format": "skeleton-conformance/1",
  "spec": "skeleton-spec/1.0-utkast",
  "section": "TimeInput",
  "description": "…",
  "cases": [ { "name": "…", "kind": "decode|confirm|source|chartAxis", … } ]
}
```

En runner i et hvilket som helst språk SKAL kjøre alle filene og alle tilfellene. Tall sammenlignes med toleranse 1e-9.

| `kind` | Inndata | `expect` |
|---|---|---|
| `decode` | `skeleton`: et innpakket element | `element`: elementnavn etter dekoding (`Unsupported` for ukjent/ugyldig); `elementType` for Unsupported; `children`: navn på barn (VStack); `fields`: dekodet modell med standardverdier anvendt (`confirmTarget` = `actionKeypath ?? keypath`; fraværende = `null`); `configurationErrors`: liste med koder fra 2.3, i rekkefølgen `invalidMin`, `invalidMax`, `minGreaterThanMax`, `invalidMinuteStep`. |
| `confirm` | `skeleton`, `candidate`: streng, eller `null` for tømming | `accepted`; ved ja `target` og `payload` (streng eller `null`); ved nei `error` (kode fra 2.6). |
| `source` | `skeleton`, `source`: verdien som leses. **Fraværende nøkkel** betyr ikke lastet; `null` betyr JSON null. | `state` (2.4); `value` når gyldig; `reason` (kode fra 2.6) når ugyldig. |
| `chartAxis` | `spec`: chart-spec; `values`: synlige dataverdier; `probe`: verdier som plasseres | `mode` (`automatic`/`fixed`); `diagnostics`: koder fra 4.1–4.2 i rekkefølge; ved `fixed` også `yMin`, `yMax`, `baseline`, `truncated`, `ticks` (4.6) og `placements`: `{value, position, clip}` (4.3). |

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
| Picker | ikke normativt beskrevet ennå |
| Visualization | bare `kind: "chart"` med `yMin`/`yMax` er normativt (avsnitt 4); resten ikke ennå |
| Audio | ikke normativt beskrevet ennå |
| AudioQueue | ikke normativt beskrevet ennå |
| Unsupported | regelen for visning er normativ (1.3); feltene er ikke beskrevet ennå |
| TimeInput | normativt (avsnitt 2) |
| DateInput | normativt (avsnitt 3) |

## 7. Implementeringsstatus per renderer (ikke normativt)

| Renderer | TimeInput | DateInput | Fast y-akse |
|---|---|---|---|
| Swift CellBase (logikk) | ja, fixtures | ja, fixtures | ja, fixtures |
| SwiftUI CellApple | ja, ikke GUI-verifisert | ja, ikke GUI-verifisert | ja, ikke GUI-verifisert |
| Web (CellScaffold `skeleton-runtime.js`) | nei | nei | nei |
| Kotlin | nei | nei | nei |

Web-rendereren avviser i dag rå ukjente elementnavn i validatoren før tegning. Den er derfor ikke i samsvar med 1.3 før det er rettet.
