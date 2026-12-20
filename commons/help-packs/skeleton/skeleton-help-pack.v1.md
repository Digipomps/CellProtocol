# Kunnskapspakke for skeleton-hjelperen (v1)

Det hjelperen i skeleton-redigereren vet: skeleton-ferdighetene og nok HAVEN-forståelse til å gi riktige råd. Bygd fra kanoniske kilder; elementlista leses fra koden.

Denne fila er generert av `commons/help-packs/skeleton/build_pack.py`. Ikke rediger den for hånd; rediger kildene.

## Elementer som finnes i skeleton-formatet

Lest fra koden (`Sources/CellBase/Skeleton/SkeletonConfigurationCheck.swift`). Bare disse kan brukes. Alt annet vises ikke.

`AttachmentField`, `Audio`, `AudioQueue`, `Button`, `ComponentSurface`, `DateInput`, `Divider`, `FileUpload`, `Grid`, `HStack`, `Image`, `List`, `NavigationBar`, `Object`, `Picker`, `Reference`, `ScrollView`, `Section`, `Spacer`, `Tabs`, `Text`, `TextArea`, `TextField`, `TimeInput`, `Toggle`, `Tree`, `VStack`, `Visualization`, `ZStack`

<!-- part:haven-grunnmur sha256:b3927d3e6a49b5301acf1c88cd28e5720cf2760e4c3ec6575714893e5632ed3e -->
## HAVEN-grunnmur for flater

Kilde: CellProtocol `commons/help-packs/skeleton/haven-grunnmur.md`

### HAVEN-grunnmur for flater

Dette er det en hjelper må vite om HAVEN for å gi riktige råd om en flate. Les koden og kontrakten til cellen når du er i tvil; denne teksten er et sammendrag, ikke en kilde som går foran koden.

#### Celler og nøkler

- En **celle** er en enhet med en eier (en identitet) og et endepunkt, for eksempel `cell:///Todo`. Alt en flate viser eller gjør, går gjennom nøkler (`keypath`) på celler.
- En nøkkel leses (`get`) eller settes (`set`). En knapp eller et felt sender en verdi til en nøkkel; en tekst eller liste leser en verdi fra en nøkkel.
- Hvilke nøkler en celle har, hva de tar og hva de gir, står i cellens **utforskningskontrakt** (explore). Bruk bare nøkler kontrakten viser. Finnes ikke nøkkelen, si det og foreslå det nærmeste som finnes; finn aldri på en nøkkel.

#### En flate er en CellConfiguration

- En flate er en JSON-fil: `cellReferences` sier hvilke celler flaten bruker, hver med en `label`; `skeleton` sier hva personen ser.
- Hver referanse må ha `subscribeFeed` (`true` eller `false`). Uten det kan ikke fila leses som en CellConfiguration.
- I skjelettet skrives en nøkkel som `<label>.<nøkkel>`. Med referansen `{ "endpoint": "cell:///Todo", "label": "todo" }` blir `todo.items` nøkkelen `items` på `cell:///Todo`.
- Samme fil vises i nettleseren (Porthole) og i appen (Binding, SwiftUI). Virker noe bare i den ene, si hvilken (se implementeringsstatus per renderer).
- Ingen kompilering trengs for en ny flate. Nye elementtyper eller ny renderer-oppførsel er utviklingsarbeid som Digipomps må godkjenne; foreslå det aldri som om det finnes.

#### Tilgang avgjøres av Agreement, ikke av flaten

- Hvem som kan lese eller sette en nøkkel, avgjøres bare av betingelsene i cellens **Agreement**. Flaten gir ingen rett. En knapp mot en nøkkel personen ikke har tilgang til, feiler hos cellen.
- Foreslå aldri å omgå tilgang. Mangler personen tilgang, si at eieren av cellen må gi den gjennom en Agreement (for eksempel en invitasjon).
- Et **formål** (`purposeRef`, `purpose://…`) beskriver hva et element eller en flate er til for. Formål er metadata og gir aldri noen rett.

#### Utkast, sjekk og bruk

- I redigereren er alt et **utkast** til personen trykker «Bruk». Det som lagres, sjekkes av den som eier siden, med sin egen skrivetilgang.
- `skeleton-check` (CellBase `SkeletonConfigurationCheck`) finner feil som dekodingen skjuler: elementer som ikke finnes, radmaler som ikke er `VStack`, deler som aldri kan ses, og handlinger personen ikke når. En fil med funn er ikke ferdig.
- Hendelser fra celler kommer som **Flow** (feed). En flate kan abonnere med `subscribeFeed` på en referanse.

#### Studentene

- Masterstudentene lager egne flater for forskningen sin (for eksempel oversikt over intervjuer, notater, data). De er ikke utviklere av HAVEN; svar med vanlige ord, og vis JSON bare når det hjelper.
- En student kan bare redigere sider hen selv har skriverett til.
<!-- /part -->

<!-- part:skill sha256:d963dd682c311da2dfeb67aeff119938b0ec49ae3e76238db7b3e3e787ce6a71 -->
## Skill: CellConfiguration og skeleton

Kilde: CellProtocol `commons/skills/cellconfiguration-skeleton-authoring/SKILL.md`

### CellConfiguration Skeleton Authoring

A HAVEN surface is a `CellConfiguration`: a JSON document that names the cells
it uses (`cellReferences`) and describes what the person sees (`skeleton`). The
same file renders in the browser (Porthole) and in the app (Binding, SwiftUI).
No compilation is needed to make a new surface.

Use this skill when the user wants help with:

- generating a new `CellConfiguration`, such as a personal dashboard
- editing an existing `CellConfiguration`, even a single element
- translating product or UI intent into skeleton JSON
- checking whether a requested UI is possible today
- finding, combining and showing data from cells through `cellReferences`,
  `keypath`s and supported composition

`<HAVEN_ROOT>` below means the folder that holds your clones of the HAVEN
repositories. Paths without it are relative to the CellProtocol repository.

#### Core Rules

- The code is the source of truth, not intuition or this text.
- Use only supported top-level `CellConfiguration` fields and supported
  `SkeletonElement` cases (see `references/schema-and-limits.md`).
- If a request depends on behaviour that is not implemented, say so clearly.
- Do not invent elements or fields, and do not add new skeleton capabilities.
  A new element or new renderer semantics is implementation work: ask
  Digipomps first.
- Run `skeleton-check` on every file before you hand it over (see
  «Check the file»).

If a request is partly unsupported, answer in two parts:

1. what can be done with today's format
2. what cannot be done without implementation work

#### Required Workflow

1. Write down the outcome the person wants, and **the actions they must be
   able to take** on the surface. That list is the acceptance contract.
2. Map it to today's `CellConfiguration` and skeleton capabilities.
3. Separate the request into: supported today; unclear, needs a source check;
   unsupported without implementation.
4. Make the data plan:
   - which cells to reference, and the `label` of each reference
   - which `keypath`s the skeleton reads from or writes to
   - whether the data needs `List`, `Reference`, `Object`, `Grid` or direct
     bindings
5. Say what is unsupported before producing the final JSON.
6. Keep the JSON minimal and valid for the current schema. When editing,
   keep the existing structure unless a redesign was asked for.
7. Run `skeleton-check`, with `--require` for every action from step 1.
8. Preview the file where the person can see it (see «Preview»), on a wide
   and a narrow screen.

#### Check the file

CellProtocol ships an executable that runs the same check as Cell
Configuration Studio:

```bash
swift run skeleton-check minflate.json
swift run skeleton-check --require todo.toggleTodo minflate.json
swift run skeleton-check --json minflate.json
```

It decodes the file with the production decoder and reports:

- files that are not JSON or not a `CellConfiguration`
- elements the format does not have (they render as nothing in the app)
- `List`/`Grid` row templates (`flowElementSkeleton`) that are not a `VStack`
  (the web renderer rejects the whole surface; the app drops the rows)
- parts of the surface that can never be seen, with the actions lost
- required actions that cannot be reached

Exit code 0 means no findings. A schema-valid file with findings is not done.

#### Visibility And Scope — read before using any condition

`SkeletonModifiers.visibility` is the most dangerous part of the format,
because its failure mode is silence.

- The renderer evaluates a condition against **the value it has at that
  position**.
- **At root there is no value.** A root-scoped condition against cell state,
  such as `todo.completedItems.0`, resolves to nothing.
- `evaluate` returns `false` when the keypath does not resolve, when the value
  differs, when the condition is malformed, and when it states no predicate.
  Four situations, one answer, no signal.
- `false` means hidden. A top-level section gated on cell state is not
  reported as broken: it never appears, while the surface looks finished.
- **Inside a row it works.** `List`/`Grid` rows and `Reference` flow elements
  pass the row value down, so conditions there can be answered.

Consequences:

- Do not gate a top-level section on cell state. Put content that should come
  and go in a `List` whose keypath yields zero or one row: an empty list
  renders nothing. Or let the cell bind content that is empty when it does not
  apply.
- `exists: false` is the only root-scoped form that is true when nothing
  resolves.
- Making root-scoped conditions resolve against cell state would be a renderer
  change. Ask Digipomps; never fold it into a surface task.

#### Reachability

A schema check cannot tell whether anyone will see the result.
`SkeletonReachabilityAudit` (CellBase) can, and `skeleton-check` runs it:

- `audit(_:)` returns every element that can never be seen, and each
  finding's `lostActionKeypaths` names what the person loses with it.
- `reachableActionKeypaths(_:)` returns what the person can actually reach.
  Check the action list from step 1 against it, by name.

#### Layout that works on a phone

- `flowElementSkeleton` must be a `VStack`, even for a single `Text`.
- Three texts side by side break mid-word on a narrow screen. Put a title and
  its detail in a `VStack`, then `Spacer`, then the button.
- `HStack` wraps only with `wrap: true`. For width-dependent layouts use
  `layoutVariants` (`maxAvailableWidth` → vertical axis), which both the web
  and the app read.
- Colours, corner radius, borders, font size and weight, and padding are
  `modifiers` fields that both renderers read. `styleRole` and `styleClasses`
  are hints: the surface must work without them.
- One primary action per step. Plain language in labels; keypaths belong in
  documentation, not on the surface.

#### Output Pattern

When the request is supported:

- a short capability check
- the data plan
- the actions the person must be able to take, and where each lives
- the final `CellConfiguration` JSON or a focused patch
- the `skeleton-check` result

When the request is partly unsupported:

- `Supported now:` concise list
- `Not supported in current skeleton:` concise list
- `Needs approval from Digipomps before implementation:` concise list
- then only the supported JSON, if it still adds value

#### Guardrails

- Prefer canonical wrapper keys like `Text`, `VStack`, `List`, `Button`.
- Do not invent elements like `Markdown`, `DatePicker`, `WebView`, `Chart`,
  `Video`, `Map` or `Table`. Charts go through `Visualization`, and only with
  the kinds the renderers support.
- Do not promise keyboard behaviour beyond what the renderer documents.
- A button grants no rights. Every action is checked by the cell against the
  person's Agreement; «denied» is access, not JSON.
- Do not treat transport input such as QR payloads or deep links as
  authority.

#### What To Escalate

Escalate instead of guessing when the request needs:

- a new skeleton element type
- new renderer semantics, including root-scoped conditions on cell state
- styling beyond the current modifiers
- media or embed capabilities not in the element enum
- key handling or event semantics the renderers do not have

Use plain language:

- `This part is not supported by today's skeleton format.`
- `This would require implementation work. I should ask Digipomps before adding it.`
- `I have not seen the rendered surface, so I have not verified that it renders.`
<!-- /part -->

<!-- part:schema-and-limits sha256:db594d6d276d7278fc463f6a46296872c691208f9a4b605f094871f8f9936e58 -->
## Skjema og grenser

Kilde: CellProtocol `commons/skills/cellconfiguration-skeleton-authoring/references/schema-and-limits.md`

### Schema And Limits

Dette dokumentet er laget for modeller som skal generere eller redigere
`CellConfiguration`.

Bruk kode som sannhetskilde:

- `Sources/CellBase/CellConfiguration/CellConfiguration.swift`
- `Sources/CellBase/Skeleton/SkeletonDescription.swift`
- `Tests/CellBaseTests/SkeletonTests.swift`

#### Top-level `CellConfiguration`

Støttede toppfelter er:

- `uuid`
- `name`
- `description`
- `discovery`
- `cellReferences`
- `skeleton`

`discovery` støtter:

- `sourceCellEndpoint`
- `sourceCellName`
- `purpose`
- `purposeDescription`
- `interests`
- `menuSlots`

`cellReferences` støtter:

- `endpoint`
- `subscribeFeed`
- `label`
- `subscriptions`
- `setKeysAndValues`

#### Supported Skeleton Elements

Dette er de faktiske `SkeletonElement`-casene som finnes i koden nå
(`decodeKnownElement` i `SkeletonDescription.swift`, sjekket 2026-12-13;
`SkeletonHelpPackTests` feiler hvis lista og koden skilles):

- Oppsett: `VStack`, `HStack`, `ZStack`, `Grid`, `ScrollView`, `Section`,
  `Tabs`, `NavigationBar`, `Spacer`, `Divider`
- Tekst og bilde: `Text`, `Image`
- Inndata: `TextField`, `TextArea`, `Toggle`, `Picker`, `TimeInput`, `DateInput`,
  `Button`, `FileUpload`
- Data: `List`, `Tree`, `Object`, `Reference`, `Visualization`
- Annet: `Audio`, `AudioQueue`, `ComponentSurface`
- `AttachmentField` (eldre alias for opplasting; bruk `FileUpload`)

Alt annet blir `Unsupported` ved dekoding og vises ikke. `skeleton-check`
rapporterer det.

##### `List`-radmal

`flowElementSkeleton` må være en `VStack`, også når raden bare er én `Text`.
Web-rendereren avviser hele flaten ellers, og Swift-dekoderen dropper malen.

##### `FileUpload`

Støtter:

- `title` / `label`
- `helperText`
- `valueKeypath` / `sourceKeypath`
- `stateKeypath`
- `actionKeypath` / `targetKeypath`
- `acceptedContentTypes` / `accept`
- `allowsMultiple` / `multiple`
- `supportsDrop`
- `maxSizeBytes`
- `uploadMode` (`metadata`, `base64`, `chunked`)
- `submitOnSelection`
- `modifiers`

Viktig:

- Renderer sender bare en kortlivet payload til mål-cellen.
- Mål-cellen må validere type/størrelse og bestemme lagring.
- Web/Porthole sender metadata + base64/chunks etter `uploadMode`.
- Apple-renderer bruker native file picker og drag/drop der plattformen støtter det.

#### Important Element Notes

##### `Text`

Støtter:

- `text`
- `url`
- `keypath`
- `modifiers`

Viktig:

- `Text` er display-orientert.
- `Text` kan hente innhold via `url` eller `keypath`.
- `Text` er ikke en redigerbar teksteditor.

##### `TextField`

Støtter:

- `text`
- `sourceKeypath`
- `targetKeypath`
- `placeholder`
- `placeholderKeypath`
- `secure`
- `secureKeypath`
- `modifiers`

Viktig:

- brukes for enkel input/binding
- ikke lov å anta avansert editoroppførsel
- se «Plassholder fra data og skjult inndata» under

##### `TextArea`

Støtter:

- `text`
- `sourceKeypath`
- `targetKeypath`
- `placeholder`
- `minLines`
- `maxLines`
- `submitOnEnter`
- `submitActionKeypath`
- `editorMode`
- `placeholderKeypath`
- `secure`
- `secureKeypath`
- `linkActionKeypath`
- `modifiers`

`editorMode` støtter:

- `plain`
- `richMarkdown`

Med `richMarkdown` viser web-rendereren `#`-overskrifter formatert og `[[lenker]]` som lenker.
`linkActionKeypath` gjør lenkene klikkbare: klikket sender `{target, heading, alias, title}`
(`[[Mål#Overskrift|Alias]]`). Teksten lagres uendret som Markdown. Web og CellApple på macOS
viser overskrifter og lenker og sender samme handling. CellApple på iOS viser `richMarkdown`
som ren tekst, så lenkene står der som `[[…]]` og er ikke klikkbare.

Viktig:

- Swift-rendereren støtter `submitOnEnter`
- `submitActionKeypath` kan brukes sammen med `submitOnEnter` når Enter skal kjøre en egen submit-action mens `targetKeypath` fortsatt brukes til løpende draft-lagring
- meta/ctrl-enter-distinksjon er dokumentert som gap
- ikke lov å love full rich text-editor eller komplett markdown-editor utover
  dagens implementasjon

##### Plassholder fra data og skjult inndata (`TextField` og `TextArea`)

- `placeholderKeypath`: ikke-tom tekst ved keypathen (trimmet) vinner over `placeholder`.
  Tom, blank, manglende eller ikke-tekst gir `placeholder` (eventuelt lokalisert). Brukes når
  samme felt skal vise ulike spørsmål per steg, for eksempel en onboarding i chatten.
- `secure: true` skjuler inndata alltid (web `type=password`, native `SecureField`). Data kan
  ikke slå det av.
- `secureKeypath`: en sann verdi (`true`, `1`, `"true"`) skjuler inndata for den tilstanden.
- Et skjult felt viser aldri verdien fra `sourceKeypath`, lagrer ikke utkast og strømmer ikke
  tastetrykk til `targetKeypath`. Verdien forlater feltet bare ved innsending, og feltet tømmes da.
- En skjult `TextArea` rendres som ett linjefelt.
- `secure` er en visningsegenskap, ikke en lagringsgaranti: cellen som tar imot verdien må selv
  holde den ute av transkript, `state`, `get`-svar og logg.
- Reglene står i `SkeletonTextInputPresentation` (CellBase) og testes mot web-rendereren med
  `fixtures/skeleton-textinput/parity.v1.json`.

##### `Image`

Støtter:

- `url`
- `name`
- `type`
- `resizable`
- `scaledToFit`
- `padding`
- `modifiers`

##### `List`

Støtter blant annet:

- `topic`
- `keypath`
- `filterTypes`
- `elements`
- `flowElementSkeleton`
- `selectionMode`
- `selectionValueKeypath`
- `selectionStateKeypath`
- `selectionActionKeypath`
- `activationActionKeypath`
- `selectionPayloadMode`
- `allowsEmptySelection`
- `modifiers`

Viktig:

- `flowElementSkeleton` er forventet som en `VStack`
- selection-felter har valideringsregler
- ikke lov å finne opp andre selection payload-modes enn de som finnes i koden

Støttede selection-modes:

- `none`
- `single`
- `multiple`

Støttede payload-modes:

- `item`
- `item_id`
- `selected_items`
- `selected_ids`

##### `Object`

Støtter:

- `elements`
- `modifiers`

Viktig:

- brukes for nøkkel/element-komposisjon
- wrapper-formen er `{ "Object": { "elements": ... } }`
- legacy unwrapped decode finnes, men bruk wrapper-form ved ny authoring

##### `Reference`

Støtter:

- `keypath`
- `topic`
- `filterTypes`
- `flowElementSkeleton`
- `scaledToFit`
- `padding`
- `modifiers`

##### `Button`

Støtter:

- `keypath`
- `label`
- `url`
- `payload`
- `downloadsResult`
- `modifiers`

Viktig:

- knappen bruker runtime-oppførsel, ikke bare schema
- ikke lov å anta avansert action-semantikk utover keypath/url/payload
- `downloadsResult: true`: handlingen svarer `{download: {fileName, mimeType, base64}}`, og
  web-rendereren lagrer filen som en nedlasting. Uten `download` i svaret viser knappen en feil.
  CellApple åpner et lagringsvindu (macOS) eller «Eksporter»-arket (iOS).

##### `Grid`

Støtter:

- `columns`
- `spacing`
- `keypath`
- `itemSkeleton`
- `elements`
- `modifiers`

Kolonner støtter:

- `fixed`
- `flexible`
- `adaptive`

##### `Toggle`

Støtter:

- `label`
- `keypath`
- `isOn`
- `modifiers`

##### `Picker`

Støtter:

- `label`
- `placeholder`
- `elements`
- `keypath`
- `optionLabelKeypath`
- `selectionValueKeypath`
- `selectionStateKeypath`
- `selectionActionKeypath`
- `selectionPayloadMode`
- `allowsEmptySelection`
- `modifiers`

#### Supported Modifiers

`SkeletonModifiers` støtter blant annet:

- layout: `padding`, `width`, `height`, `maxWidthInfinity`,
  `maxHeightInfinity`, `hAlignment`, `vAlignment`
- surface: `background`, `cornerRadius`, `shadowRadius`, `shadowX`, `shadowY`,
  `shadowColor`, `borderWidth`, `borderColor`, `opacity`, `hidden`
- text: `foregroundColor`, `fontStyle`, `fontSize`, `fontWeight`, `lineLimit`,
  `multilineTextAlignment`, `minimumScaleFactor`
- metadata: `styleRole`, `styleClasses`

Viktig:

- `styleRole` og `styleClasses` er ikke full CSS eller full theme-engine
- bruk dem som metadata, ikke som garanti for ferdig styling

#### Canonical Authoring Guidance

Ved ny authoring:

- bruk canonical wrapper keys
- bruk eksplisitte og eksisterende felt
- hold JSON minimal
- ikke legg inn felt som ikke finnes i `Codable`-modellene
- ikke anta at decode av legacy-shapes betyr at de bør genereres på nytt

#### Practical Composition Guidance

Når ønsket er aa finne, sette sammen og vise data fra celler:

- bruk `cellReferences` til aa koble inn celler som konfigurasjonen avhenger av
- bruk tydelige `label`s paa referansene
- bruk `keypath`/`sourceKeypath`/`targetKeypath` for aa lese og skrive data
- bruk enkel `Text` eller `TextField`/`TextArea` naar du bare trenger direkte
  binding
- bruk `List` naar du viser en samling
- bruk `Reference` naar en feed/topic skal vises gjennom en referanseflate
- bruk `Object` naar du trenger strukturert sammensetning av navngitte felt
- bruk `Grid` kun naar rutelayout faktisk trengs og er enklere enn nested
  stacks

Modellen skal alltid kunne forklare:

- hvilken celle data kommer fra
- hvilket keypath som leses
- hvilket keypath som eventuelt skrives til
- hvorfor valgt skeleton-struktur passer dataformen

#### When To Prefer Which Element

- `Text`: enkeltfelt eller enkel avledet tekst
- `TextField`: enkel brukerinput til ett target-keypath
- `TextArea`: lengre input eller editor-lignende flyt innenfor dagens grenser
- `List`: liste over `ValueType`-elementer, gjerne med `flowElementSkeleton`
- `Reference`: feed/topic-basert visning
- `Object`: navngitt sammensatt blokk
- `VStack`/`HStack`/`ZStack`: layoutkomposisjon
- `Section`/`ScrollView`: struktur og scroll
- `Grid`: kort- eller matrisevisning
- `Toggle`/`Picker`: enkel kontrollflate mot tilstand eller valg
- `Tabs`: flere paneler i samme flate (`activeTabStateKeypath`, `panels`)
- `FileUpload`: alt som tar imot en fil

#### Known Limits And Gaps

Dette skal rapporteres tydelig til brukeren hvis det etterspørres:

- ingen generisk CSS-/class-style engine i SwiftUI-rendereren
- `Text` er ikke en redigerbar editor-node
- `TextArea` har ikke full meta/ctrl-enter-paritet dokumentert i Swift
- ikke støttede elementer skal ikke improviseres

#### Hard Stop Conditions

Stopp og si fra til Digipomps før implementering hvis ønsket krever:

- ny skeleton-elementtype
- ny renderer-semantikk
- ny stylingmotor
- filopplasting/media/embed utover det som faktisk finnes i enumen
- andre nye capabilities som ikke allerede er kodet
<!-- /part -->

<!-- part:examples sha256:5a03b1c5ab19fe3c528093314e2193fe3536db731bb079e82dbd73e21dee7d59 -->
## Eksempler

Kilde: CellProtocol `commons/skills/cellconfiguration-skeleton-authoring/references/examples.md`

### Examples

#### Minimal `CellConfiguration`

```json
{
  "name": "Test Config",
  "cellReferences": [
    {
      "endpoint": "cell:///Example",
      "label": "example",
      "subscribeFeed": true,
      "subscriptions": [],
      "setKeysAndValues": [
        { "key": "example.set", "value": "hello" }
      ]
    }
  ],
  "skeleton": {
    "Text": { "text": "Hello" }
  }
}
```

#### Minimal `Text`

```json
{
  "Text": { "text": "Hello" }
}
```

#### `List` with `flowElementSkeleton`

```json
{
  "List": {
    "flowElementSkeleton": {
      "VStack": [
        { "Text": { "text": "Item" } }
      ]
    }
  }
}
```

#### Safe authoring pattern

Når en bruker ber om en mer avansert UI:

1. kartlegg hvilke deler som kan uttrykkes med dagens elementer
2. kall ut det som mangler eksplisitt
3. ikke finn opp nye elementer

Eksempel på riktig responsmønster:

- `Supported now:` `VStack`, `Text`, `Button`, `List`, `Grid`, `Toggle`
- `Not supported in current skeleton:` innebygd video, kart, ny custom chart
- `Needs approval from Digipomps before implementation:` nytt `Video`-element
<!-- /part -->

<!-- part:skeleton-spec sha256:4f717bb27124636115fae0ed9050da3afcf3b432c227a266c309ed9ac0c85bcb -->
## Skeleton-spesifikasjonen (utdrag)

Kilde: CellProtocol `Docs/SkeletonSpec/SKELETON-SPEC.md`

#### 1. Rammeverk (normativt)

##### 1.1 Hva samsvar betyr

En renderer er i samsvar med `skeleton-spec/1.2-utkast` for et element når

1. den dekoder elementet slik avsnittet for elementet sier,
2. den gir samme utfall som samsvarsfixturene for elementet (avsnitt 5), og
3. den synlige oppførselen og det den sender følger de normative reglene i avsnittet.

Pikselidentisk grafikk er ikke et krav. Samme betydning er et krav: samme verdier, samme grenser, samme feil og samme payload.

En renderer SKAL oppgi hvilke elementer den er i samsvar med. Et element som ikke er nevnt, regnes som ikke støttet.

##### 1.2 Elementinnpakning

Et Skeleton-element er et JSON-objekt med nøyaktig én nøkkel. Nøkkelen er elementnavnet i UpperCamelCase, og verdien er et objekt med elementets felt:

```json
{ "TimeInput": { "keypath": "sleep.start", "minuteStep": 15 } }
```

Feltnavn er lowerCamelCase. Et objekt med null eller flere enn én nøkkel der et element er ventet, SKAL behandles som et ukjent element (1.3).

##### 1.3 Ukjente elementer

Et elementnavn rendereren ikke kjenner, SKAL gi en synlig Unsupported-visning på elementets plass. Visningen BØR vise elementnavnet. Rendereren SKAL IKKE krasje, og SKAL IKKE fjerne elementet uten å vise noe. Søsken og forelder SKAL tegnes som vanlig.

Det samme gjelder et kjent element som ikke kan dekodes fordi et påkrevd felt mangler eller har feil JSON-type: det SKAL vises som Unsupported med elementnavnet og en grunn.

Merk (kjent avvik, ikke normativt): Swift-dekoderen kan i dag oppgi feil `elementType` for et ukjent element hvis elementobjektet har nøyaktig ett felt. Fixturene bruker derfor ukjente elementer med to felt. Se RC-rapporten.

##### 1.4 Ukjente felt

Et felt rendereren ikke kjenner i et kjent element, SKAL ignoreres. Det SKAL IKKE gjøre elementet ugyldig. Et valgfritt `id` som ikke er en gyldig UUID, SKAL også ignoreres for TimeInput og DateInput (rendereren lager sin egen identitet).

##### 1.4a Åpne verdier (ny i 1.2)

Et felt som er innført fra og med 1.2 og har et fast sett strengverdier, er en *åpen verdi*. Det gjelder `presentationStyle` (8), `display.layout` (9) og `inputMode` (12).

- En åpen verdi SKAL leses som fri streng, ikke som lukket oppramsing.
- En ukjent verdi, eller en annen JSON-type enn streng, SKAL gi feltets standardverdi. Elementet SKAL IKKE bli ugyldig.
- Rendereren BØR gi diagnostikk for en ukjent verdi.

Felt som allerede er lukkede verdier i 1.1 (`selectionPayloadMode`, `presentation.kind`, `timeZone`), beholder dagens regel. Å endre dem ville endre betydning (1.6).

##### 1.5 `spec` i Visualization

`Visualization.spec` er et åpent objekt som tolkes etter `kind`. Ukjente felt i `spec` SKAL ignoreres. Nye felt i `spec` legges til gjennom denne spesifikasjonen, slik `yMin`/`yMax` er lagt til i avsnitt 4.

En eldre renderer som ikke kjenner et nytt `spec`-felt, tegner diagrammet med sin gamle betydning. Det er strukturell kompatibilitet, ikke lik betydning. Konfigurasjoner som er avhengige av et nytt felt for å bli forstått riktig (for eksempel fast akse for sammenligning), BØR bare distribueres til klienter som oppgir samsvar for feltet.

##### 1.6 Versjonering og nye elementer

- Versjonen skrives `skeleton-spec/<hoved>.<minor>[-utkast]`. Et nytt element eller et nytt valgfritt felt øker minor. En endring av betydningen til et eksisterende felt øker hoved.
- Et nytt element eller felt SKAL først beskrives her, med samsvarsfixtures, **før** renderer-kode skrives. Renderer-koden skal deretter få fixturene grønne.
- Plattformuavhengige regler (parse, validering, payload, akseberegning) BØR ligge i én ren funksjon per språk, testet av de samme fixturene, slik at rendereren bare tegner.

##### 2.1 Felt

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

#### 3. DateInput (normativt)

Gregoriansk kalenderdato med eksplisitt bekreftelse. Alle regler i avsnitt 2 gjelder, med disse forskjellene:

- Felt: som TimeInput (også `minKeypath`, `maxKeypath` og `timeZone`), men uten `minuteStep`. Et `minuteStep` på DateInput er et ukjent felt og SKAL ignoreres (1.4).
- Verdi: nøyaktig `yyyy-MM-dd`, fire sifre år `0001`–`9999`, to sifre måned og dag, og datoen SKAL finnes i den proleptiske gregorianske kalenderen (skuddår: delelig med 4, unntatt hundreår som ikke er delelig med 400). `2023-02-29`, `1900-02-29`, `0000-01-01`, `2026-1-3` og `2026-12-03T00:00` er ugyldige.
- Med `timeZone: "floating"` (standard): ingen tidssone og ingen UTC-konvertering. En dato er ikke et tidspunkt. Rendereren SKAL IKKE avlede datoen fra et tidspunkt i en tidssone.
- Med `timeZone: "user"`: verdien er starten av dagen i brukerens sone, uttrykt i UTC (2.8). Samme tidspunkt kan gi ulik lokal dato i ulike soner.
- `min`/`max` er inklusive datoer i samme format (`yyyy-MM-dd`), også med `"user"`. Feilkoder som i 2.3 (uten `invalidMinuteStep`).
- Valideringsrekkefølge som i 2.6 (uten steg og uten `nonexistentLocalTime`).

To floating-felt, en DateInput og en TimeInput, identifiserer ikke alene et tidspunkt. Bruk `timeZone: "user"` når verdien skal være et tidspunkt. Varighet over sommertid krever fortsatt en egen domenekontrakt.

#### 6. Elementer som ikke er normativt beskrevet ennå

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

#### 7. Implementeringsstatus per renderer (ikke normativt)

| Renderer | TimeInput/DateInput 1.0 | 1.1: Picker `kind`, keypath-grenser, `timeZone` | Fast y-akse med minstehøyde |
|---|---|---|---|
| Swift CellBase (logikk) | ja, fixtures | ja, fixtures | ja, fixtures |
| SwiftUI CellApple | ja, ikke GUI-verifisert | ja, ikke GUI-verifisert; brukerens sone er enhetens sone (profilsonen er ikke koblet inn ennå) | ja, ikke GUI-verifisert |
| Web (CellScaffold `skeleton-runtime.js`) | nei | nei | nei |
| Kotlin | ja, fixtures | ja, fixtures og Compose, ikke prøvd på enhet; brukerens sone er enhetens sone; manglende nøkkel blir `null` etter første lesing (avvik fra 2.4a) | ja, fixtures og Compose; akseverdier tegnes ikke (KAN) |

Kotlin-statusen er Vegars egen melding (sekvens 71, 7. desember 2026). Vi har ikke kjørt den.

Ingen renderer har noe av 1.2 ennå. 1.3 (avsnitt 14–17) er implementert i Swift CellBase (regler og fixtures), SwiftUI CellApple og web; Kotlin har det ikke ennå. Kjent avvik i SwiftUI: tekstspor fra `captionsURL` (15) vises ikke, fordi AVKit ikke tar et separat WebVTT-spor uten egen sammenfletting; web viser dem. Avsnitt 8–13 beskriver i flere tilfeller dagens oppførsel i Swift eller web, og der de to er uenige, står det i teksten.

Web-rendereren avviser i dag rå ukjente elementnavn i validatoren før tegning. Den er derfor ikke i samsvar med 1.3 før det er rettet.

##### 8.1 Felt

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
<!-- /part -->

<!-- part:book-12 sha256:b6de7c241625e6fc108e65dade6cebb894de16b1d219ac851a73d34b99a357d4 -->
## Book 12: Skeleton (utdrag)

Kilde: CellProtocolDocuments `Book/12_Skeleton_Spec.md`

#### 1. Encoding Rule (All Elements)

Each element is encoded as a **single-key object** where the key is the element type and the value is that element’s payload.

Example:

```json
{
  "Text": { "text": "Hello" }
}
```

Lists of elements are encoded as arrays of these single-key objects:

```json
{
  "VStack": [
    { "Text": { "text": "Title" } },
    { "Image": { "name": "Logo" } }
  ]
}
```

#### 2. Modifiers

Many elements accept `modifiers`. The available fields are:

- `padding` (Double)
- `maxWidthInfinity` (Bool)
- `maxHeightInfinity` (Bool)
- `width` (Double)
- `height` (Double)
- `hAlignment` ("leading" | "center" | "trailing")
- `vAlignment` ("top" | "center" | "bottom")
- `background` (hex color string, e.g. `#RRGGBB` or `#RRGGBBAA`)
- `cornerRadius` (Double)
- `shadowRadius` (Double)
- `shadowX` (Double)
- `shadowY` (Double)
- `shadowColor` (hex color string)
- `borderWidth` (Double)
- `borderColor` (hex color string)
- `opacity` (Double)
- `hidden` (Bool)
- `visibility` (object; conditional presentation rule)
- `foregroundColor` (hex color string)
- `fontStyle` (String)
- `fontSize` (Double)
- `fontWeight` (String)
- `lineLimit` (Int)
- `multilineTextAlignment` (String)
- `minimumScaleFactor` (Double)
- `styleRole` (String)
- `styleClasses` (String array)
- `motionHint` (String enum: `appear` | `expand` | `collapse` |
  `minimize` | `restore` | `replace` | `emphasize`)
- `motionSourceRole` (String)
- `presentation` (object; overlay/drawer/sheet/popover/modal behavior for an
  existing element)

Source:

- `CellProtocol/Sources/CellBase/Skeleton/SkeletonDescription.swift`

Motion note:

- `motionHint` is semantic metadata, not renderer-owned keyframes. It tells
  Porthole/Binding why an element appeared or changed.
- `motionSourceRole` points to a semantic source such as `chat-composer`,
  `suggestion-card` or `minimized-helper-pill`.
- Renderers must respect reduced-motion preferences and may replace movement
  with fade/highlight or no animation.
- Motion must never be the only signal that a component appeared.

##### 2.1 Conditional Visibility

`modifiers.visibility` is a presentation-only conditional rule. New renderers
evaluate it against data that is already present in the render context.

Example:

```json
{
  "Text": {
    "text": "Invite helper",
    "modifiers": {
      "visibility": {
        "when": {
          "scope": "root",
          "keypath": "chat.intent.kind",
          "equals": "invite"
        }
      }
    }
  }
}
```

Rule fields:

- `when` (object, optional): condition expression. If absent, the element is
  visible unless `hidden` is true.
- `scope` (`root` | `item` | `context`, optional): defaults to `root`.
- `keypath` (String, optional): dot-path inside the selected scope.
- `exists` (Bool, optional): checks whether the keypath resolves.
- `equals` (JSON value, optional): compares resolved value for equality.
- `notEquals` (JSON value, optional): inverse equality check.
- `in` (array, optional): resolved value must match one listed value.
- `contains` (JSON value, optional): list membership or string substring check.
- `allOf` (array of conditions, optional): all children must be true.
- `anyOf` (array of conditions, optional): at least one child must be true.
- `not` (condition, optional): child must be false.

Semantics:

- `modifiers.hidden: true` has precedence and always hides the element.
- A malformed condition, missing keypath value, or failed comparison evaluates
  to hidden. This is a fail-closed rendering rule.
- `root` reads from the skeleton root data. `item` reads from the current
  row/item when rendering list/grid/reference item skeletons. `context` reads
  from the nearest render context and may be the root or item depending on the
  renderer.
- Conditions do not perform asynchronous Cell reads. They must not use
  `cell://` as a hidden data-fetch mechanism.
- Root-scoped visibility keypaths that read Cell state must be validated against
  Explore contracts just like `Text.keypath`, `List.keypath`, and action
  bindings.

Compatibility:

- JSON with `modifiers.visibility` remains parser-compatible with older
  decoders that ignore unknown modifier fields.
- Older renderers that do not implement `visibility` will show the element.
  Therefore conditionals must not be used to enforce authorization, consent,
  grants, privacy, or sensitive data minimization. Cells and resolver policy
  must still withhold data and deny actions.
- A top-level `{ "Conditional": ... }` element is not part of the v1 format.
  Unknown wrapper elements still fail in current Swift decoding.

##### 2.2 Presentation

`modifiers.presentation` gives an existing skeleton element first-class
overlay/popup/sheet behavior without introducing new element wrappers.
`presentation` is presentation metadata only. It must not be used for
authorization, grants, privacy, consent, or data minimization.

Portable skeletons should keep `modifiers.visibility` as the source of truth for
whether the presentation is open. `openStateKeypath` is optional metadata for
tooling and diagnostics, not a replacement for `visibility`.

Fields:

- `kind` (`overlay` | `drawer` | `sheet` | `popover` | `modal`, required)
- `placement` (`leading` | `trailing` | `top` | `bottom` | `center` |
  `anchor`, optional)
- `closeActionKeypath` (String, optional): action dispatched when the renderer
  dismisses the presentation
- `openStateKeypath` (String, optional): simple state keypath corresponding to
  the visibility rule
- `dismissOnBackdrop` (Bool, optional): whether clicking outside dispatches the
  close action
- `backdropStyle` (`none` | `dim` | `blur`, optional)
- `escapeKeyBehavior` (`disabled` | `closeAction`, optional)
- `focusTrap` (Bool, optional): modal presentations should trap focus; drawers
  and popovers should opt in only when they truly block background interaction
- `anchorRole` / `anchorKeypath` (String, optional): portable popover anchoring
  hints
- `zIndex` (Int, optional): ordering hint within the renderer presentation stack
- `mobileFallback` (object, optional): `kind` and/or `placement` override for
  narrow/mobile layouts
- `accessibilityLabel` (String, optional): label for dialog-like presentations
  when the renderer cannot infer one from visible content

Dismiss semantics:

- If `dismissOnBackdrop` is true or `escapeKeyBehavior` is `closeAction`, the
  skeleton should provide `closeActionKeypath`.
- Porthole dispatches close actions with a payload shaped like
  `{ "source": "skeleton.presentation", "reason": "escape|backdrop", ... }`.
- Only the topmost open presentation should handle Escape, backdrop clicks, and
  focus trapping.

Accessibility:

- `modal` must make background content inert before setting `aria-modal=true`.
- Focus should move into a modal on open and return to the previous focused
  element on close.
- Non-modal `drawer`, `sheet`, and `popover` presentations must not claim modal
  semantics unless the renderer actually blocks background interaction.

Example:

```json
{
  "Section": {
    "header": { "Text": { "text": "Card details" } },
    "content": [],
    "modifiers": {
      "visibility": {
        "when": {
          "keypath": "workItems.state.selectedItemIsOpen",
          "equals": true
        }
      },
      "presentation": {
        "kind": "drawer",
        "placement": "trailing",
        "closeActionKeypath": "workItems.clearSelection",
        "openStateKeypath": "workItems.state.selectedItemIsOpen",
        "dismissOnBackdrop": false,
        "backdropStyle": "none",
        "escapeKeyBehavior": "closeAction",
        "focusTrap": false,
        "zIndex": 10,
        "mobileFallback": { "kind": "sheet", "placement": "bottom" },
        "accessibilityLabel": "Card details"
      }
    }
  }
}
```

#### 3. Elements

##### 3.1 Text

```json
{ "Text": { "text": "Hello", "modifiers": { "fontStyle": "title2" } } }
```

Fields:
- `text` (String, optional)
- `url` (String, optional, `cell://` URL)
- `keypath` (String, optional)
- `modifiers` (optional)

Behavior:
- If `keypath` is present and user data is provided, it is resolved from the user info object.
- If `url` is present, the cell is resolved and `get` is called.

##### 3.2 TextField

```json
{ "TextField": { "placeholder": "Type...", "sourceKeypath": "profile.name" } }
```

Fields:
- `text` (String, optional)
- `sourceKeypath` (String, optional)
- `targetKeypath` (String, optional)
- `placeholder` (String, optional)
- `modifiers` (optional)

##### 3.3 Image

```json
{ "Image": { "name": "AppIcon", "resizable": true, "scaledToFit": true } }
```

Fields:
- `url` (String, optional)
- `name` (String, optional)
- `type` (String, optional: png | jpeg | gif)
- `resizable` (Bool, optional)
- `scaledToFit` (Bool, optional)
- `padding` (Double, optional)
- `modifiers` (optional)

Renderer note:
- Web runtime can resolve `url` directly to `<img src=...>`.
- The canonical Apple renderer now supports remote `url` loading through `AsyncImage`, with local/system fallback when loading fails.

##### 3.4 Spacer

```json
{ "Spacer": { "width": 8 } }
```

Fields:
- `width` (Double, optional)
- `modifiers` (optional)

##### 3.5 HStack / VStack

```json
{ "HStack": [ { "Text": { "text": "A" } }, { "Text": { "text": "B" } } ] }
```

```json
{ "VStack": [ { "Text": { "text": "A" } }, { "Text": { "text": "B" } } ] }
```

```json
{
  "HStack": {
    "elements": [
      { "Text": { "text": "A" } },
      { "Text": { "text": "B" } }
    ],
    "spacing": 12,
    "modifiers": {
      "padding": 8
    }
  }
}
```

Fields:
- `elements` (array of `SkeletonElement`)
- `spacing` (Double, optional)
- `modifiers` (optional)

Encoding note:
- Bare array form is still valid and remains the compact encoding for simple stacks without `spacing` or `modifiers`.
- Object form with `elements` is the portable form when `spacing` or stack-level `modifiers` are used.

##### 3.6 List

```json
{
  "List": {
    "topic": "feed.topic",
    "keypath": "cell:///Porthole/feed",
    "filterTypes": ["event"],
    "selectionMode": "single",
    "selectionValueKeypath": "agreementId",
    "selectionStateKeypath": "workbench.selection.set",
    "activationActionKeypath": "workbench.selection.open",
    "selectionPayloadMode": "item_id",
    "elements": [],
    "modifiers": { "padding": 8 }
  }
}
```

Fields:
- `topic` (String, optional)
- `keypath` (String, optional)
- `filterTypes` (String array, optional)
- `selectionMode` (String, optional: `none` | `single` | `multiple`)
- `selectionValueKeypath` (String, optional, row-relative keypath used to derive stable selected values)
- `selectionStateKeypath` (String, optional, explicit `set` target for publishing the current selection snapshot)
- `selectionActionKeypath` (String, optional, explicit `set` target fired on user selection change)
- `activationActionKeypath` (String, optional, explicit `set` target fired on explicit row activation)
- `selectionPayloadMode` (String, optional: `item` | `item_id` | `selected_items` | `selected_ids`)
- `allowsEmptySelection` (Bool, optional)
- `elements` (ValueTypeList, optional)
- `flowElementSkeleton` (VStack, optional)
- `modifiers` (optional)

Note: `flowElementSkeleton` is the canonical spelling in code.

Behavior:
- If no selection fields are present, `List` behaves as a read-only/render-only list like before.
- Renderers may keep local visual selection state, but must not invent hidden remote writes.
- `selectionStateKeypath`, `selectionActionKeypath`, and `activationActionKeypath` may only trigger because of explicit user interaction.
- They must not trigger on initial render, decode, refresh, or because a row disappeared from the backing dataset.
- Selection is distinct from activation:
  - selection updates selection state
  - activation performs an explicit action
- Multi-select payload order must follow source list order, not click order.
- If `selectionPayloadMode` is `item_id` or `selected_ids`, `selectionValueKeypath` is required.

Deterministic selection payload contract:

Single-select example:

```json
{
  "selectionMode": "single",
  "trigger": "select",
  "selectedIndex": 2,
  "selected": "agreement-123"
}
```

Multi-select example:

```json
{
  "selectionMode": "multiple",
  "trigger": "select",
  "selectedIndices": [1, 3, 4],
  "selected": ["agreement-101", "agreement-204", "agreement-205"]
}
```

Activation example:

```json
{
  "selectionMode": "single",
  "trigger": "activate",
  "selectedIndex": 2,
  "selected": "agreement-123"
}
```

##### 3.6a Picker

```json
{
  "Picker": {
    "label": "Velg spor",
    "placeholder": "Velg et spor",
    "keypath": "conferencePublishedContent.state.program.tracks",
    "optionLabelKeypath": "title",
    "selectionValueKeypath": "id",
    "selectionStateKeypath": "contentPublishing.selectDraftTrack",
    "selectionActionKeypath": "contentPublishing.selectDraftTrack",
    "selectionPayloadMode": "item_id",
    "allowsEmptySelection": false
  }
}
```

Fields:
- `label` (String, optional)
- `placeholder` (String, optional)
- `keypath` (String, optional)
- `elements` (ValueTypeList, optional)
- `optionLabelKeypath` (String, optional)
- `selectionValueKeypath` (String, optional, required for `item_id` / `selected_ids`)
- `selectionStateKeypath` (String, optional)
- `selectionActionKeypath` (String, optional)
- `selectionPayloadMode` (`item` | `item_id` | `selected_items` | `selected_ids`, optional)
- `allowsEmptySelection` (Bool, optional)
- `modifiers` (optional)

Notes:
- `Picker` is intentionally a thin single-selection primitive over the same payload contract as `List`.
- The payload shape on selection is the same canonical object used by list single-selection:
  - `selectionMode`
  - `trigger`
  - `selectedIndex`
  - `selected`
- Apple renders `Picker` as a native menu-style picker.
- Web renders `Picker` as a native `<select>` and uses the same `selectionActionKeypath` / `selectionStateKeypath` flow as list selection.

##### 3.7 Object

```json
{
  "Object": {
    "elements": {
      "title": { "Text": { "text": "Hello" } },
      "value": { "Text": { "text": "42" } }
    }
  }
}
```

Fields:
- `elements` (map of string → SkeletonElement)
- `modifiers` (optional)

Encoding now uses the wrapped `{ "Object": ... }` form. Decoding also accepts legacy unwrapped objects that contain `elements` at the top level.

##### 3.8 Reference

```json
{
  "Reference": {
    "topic": "test",
    "keypath": "cell:///Porthole/eventTest",
    "flowElementSkeleton": {
      "VStack": [
        { "Text": { "text": "Item" } }
      ]
    }
  }
}
```

Fields:
- `topic` (String)
- `keypath` (String)
- `filterTypes` (String array, optional)
- `flowElementSkeleton` (VStack, optional)
- `scaledToFit` (Bool, optional)
- `padding` (Double, optional)
- `modifiers` (optional)

##### 3.9 Button

```json
{
  "Button": {
    "keypath": "action.doThing",
    "label": "Run",
    "payload": { "string": "hello" }
  }
}
```

Fields:
- `keypath` (String)
- `label` (String)
- `url` (String, optional)
- `payload` (ValueType, optional)
- `modifiers` (optional)

Behavior:
- A non-empty `keypath` executes `get` or `set` on the target cell depending on whether `payload` is set. Existing Cell/resolver semantics remain unchanged even when `url` is also present.
- An empty `keypath` together with a non-empty `url` is an explicit, user-initiated navigation button. It is not a Cell action and must never navigate before the user activates it.
- Navigation accepts absolute HTTPS URLs. HTTP is accepted only for loopback development hosts (`localhost`, `*.localhost`, `127.0.0.0/8`, or `::1`). Credentials and arbitrary schemes are rejected.
- Relative navigation URLs are resolved against a trusted host base and must remain same-origin. Protocol-relative URLs such as `//other.example/path` are rejected.
- Native hosts resolve relative URLs against `CELL_SCAFFOLD_PUBLIC_BASE_URL`, then `PUBLIC_BASE_URL`. Web hosts use their explicitly configured navigation base or current trusted origin.
- A rejected navigation target renders as unavailable and must not fall through to Cell action execution.

##### 3.10 Divider

```json
{ "Divider": { } }
```

Fields:
- `modifiers` (optional)

##### 3.11 ScrollView

```json
{
  "ScrollView": {
    "axis": "vertical",
    "elements": [ { "Text": { "text": "Item" } } ]
  }
}
```

Fields:
- `axis` (String, optional)
- `elements` (array of SkeletonElement)
- `modifiers` (optional)

##### 3.12 Section

```json
{
  "Section": {
    "header": { "Text": { "text": "Header" } },
    "content": [ { "Text": { "text": "Row" } } ]
  }
}
```

Fields:
- `header` (SkeletonElement, optional)
- `footer` (SkeletonElement, optional)
- `content` (array of SkeletonElement)
- `modifiers` (optional)

Important:
- `content` is an array. A single wrapped element must still be encoded inside an array.

##### 3.13 ZStack

```json
{
  "ZStack": {
    "elements": [
      { "Image": { "name": "Background" } },
      { "Text": { "text": "Overlay" } }
    ]
  }
}
```

Fields:
- `elements` (array of SkeletonElement)
- `modifiers` (optional)

##### 3.14 Grid

```json
{
  "Grid": {
    "columns": [
      { "type": "adaptive", "min": 120, "max": 200 }
    ],
    "spacing": 8,
    "keypath": "conferenceParticipantShell.state.matches.recommendations",
    "itemSkeleton": {
      "Section": {
        "content": [
          { "Text": { "keypath": "title" } },
          { "Text": { "keypath": "detail" } }
        ]
      }
    }
  }
}
```

Fields:
- `columns` (array of `{ type, value?, min?, max? }`)
- `spacing` (Double, optional)
- `keypath` (String, optional)
- `itemSkeleton` (SkeletonElement, optional)
- `elements` (array of SkeletonElement, optional)
- `modifiers` (optional)

Behavior:
- `elements` is for static grids.
- `keypath + itemSkeleton` is the portable pattern for data-bound card grids.
- Grid keeps an internal `id` for SwiftUI identity, but the portable JSON form does not need to encode it.

##### 3.15 Toggle

```json
{
  "Toggle": {
    "label": "Enabled",
    "keypath": "settings.enabled",
    "isOn": false
  }
}
```

Fields:
- `label` (String)
- `keypath` (String)
- `isOn` (Bool)
- `modifiers` (optional)

##### 3.16 Visualization

`Visualization` is the generic skeleton element for renderer-owned visual surfaces. Maps use the existing element with `kind: "map"`; do not introduce product-specific map element names.

Portable map skeleton pattern:

```json
{
  "Visualization": {
    "kind": "map",
    "keypath": "spatial.state.map",
    "stateKeypath": "spatial.state.selection",
    "actionKeypath": "spatial.selectFeature"
  }
}
```

Fields:
- `kind` (String, required; `map` is the portable spatial map kind)
- `keypath` (String, optional, resolves the visualization data/spec from state)
- `stateKeypath` (String, optional, resolves current selection/state)
- `actionKeypath` (String, optional, fired only by explicit user interaction)
- `spec` (ValueType, optional inline spec)
- `modifiers` (optional)

`kind: "map"` expects a `MapVisualizationSpec`:

```json
{
  "coordinateSpace": "geospatial",
  "base": {
    "kind": "tiles",
    "urlTemplate": "https://tiles.example/{z}/{x}/{y}.png",
    "attribution": "Map data attribution"
  },
  "viewport": {
    "center": [10.7522, 59.9139],
    "zoom": 14
  },
  "fit": "fitFeatures",
  "features": [
    {
      "id": "artifact-oslo-1",
      "geometry": {
        "type": "point",
        "coordinates": [10.7522, 59.9139]
      },
      "label": "Coffee note",
      "selectable": true,
      "properties": {
        "schema": "haven.spatial.feature.v1",
        "featureId": "artifact-oslo-1",
        "kind": "artifact",
        "positionDisclosure": "coarse",
        "accuracyMeters": 250,
        "purposeRefs": ["personal.chat.assist.spatial-query"],
        "interestRefs": ["coffee"],
        "matchExplanation": {
          "summary": "Matched purpose and interest.",
          "matchedPurposeRefs": ["personal.chat.assist.spatial-query"],
          "matchedInterestRefs": ["coffee"],
          "score": 13
        },
        "contactEndpoint": {
          "endpointId": "contact-anna",
          "displayName": "Anna",
          "cellEndpoint": "cell:///ContactEndpoint"
        },
        "mediaRefs": [
          {
            "id": "image-1",
            "kind": "image",
            "cellEndpoint": "cell:///Media/image-1",
            "previewKeypath": "preview"
          },
          {
            "id": "anchor-1",
            "kind": "ar"
          }
        ],
        "visibility": "nearby",
        "expiresAt": "2026-05-29T12:00:00Z",
        "sourceCellEndpoint": "cell:///SpatialArtifact",
        "proofRefs": ["proof:publisher-consent"]
      }
    }
  ],
  "revision": "spatial-v1"
}
```

Map spec fields:
- `coordinateSpace`: `geospatial` or `planar`
- `base`: optional `tiles` or `image` base. Omit it when the host owns the provider/base-map policy.
- `viewport`: optional `center`, `zoom`, or `bounds`
- `fit`: `manual`, `fitBase`, or `fitFeatures`
- `features`: array of point/polyline/polygon features
- `revision`: optional stable revision string for renderer diffing

Spatial feature payload:
- `MapVisualizationFeature.properties` may carry `schema: "haven.spatial.feature.v1"`.
- Required identity fields are `featureId`, `kind`, `positionDisclosure`, `purposeRefs`, `visibility`, and `expiresAt`.
- Optional context fields are `accuracyMeters`, `interestRefs`, `matchExplanation`, `contactEndpoint`, `mediaRefs`, `sourceCellEndpoint`, and `proofRefs`.
- `contactEndpoint` must be a safe `ContactEndpointCell` reference. Do not expose raw routes, push tokens, global user IDs, or private owner hashes.
- Media is represented as refs, not blobs. AR in v1 is either `mediaRefs[].kind = "ar"` or `kind = "arAnchor"` with a normal marker fallback.

Privacy defaults:
- Coarse, time-limited position is the default.
- Precise position requires an explicit grant.
- Spatial publication requires an explicit purpose and TTL.
- Expired or revoked features must not project into the map.
- Co-Pilot may query, explain, or draft; publish/revoke actions require an explicit user action.

Renderer notes:
- Web uses Leaflet for portable map rendering and should keep the base provider neutral. If `tile.openstreetmap.org` tiles are used, the host must follow OSMF tile policy for attribution, identifiable client behavior, caching, and no bulk/offline prefetch.
- Apple uses MapKit for geospatial maps and planar rendering for image/floor maps.
- Real AR camera overlays are a host capability, not part of the v1 skeleton map contract.

References for this contract:
- OSMF tile policy: https://operations.osmfoundation.org/policies/tiles/
- W3C Geolocation privacy guidance: https://www.w3.org/TR/geolocation/
- Leaflet layer/vector/GeoJSON reference: https://leafletjs.com/reference.html
- Apple MapKit reference: https://developer.apple.com/documentation/mapkit

`kind: "calendar"` expects a `CalendarVisualizationSpec` backed by canonical
HAVEN calendar data. Do not introduce a new `Calendar` skeleton element; the
portable renderer surface is still `Visualization`.

Portable calendar skeleton pattern:

```json
{
  "Visualization": {
    "kind": "calendar",
    "keypath": "calendar.state.visualization",
    "stateKeypath": "calendar.state.selectedOccurrenceID",
    "actionKeypath": "calendar.queryOccurrences"
  }
}
```

`CalendarVisualizationSpec` fields:
- `schema`: `haven.calendar.visualization.v1`
- `view`: `agenda`, `day`, `week`, `month`, or `timeline`
- `range`: object with `startAt` and `endAt`
- `timezone`: IANA timezone string or `UTC`
- `itemsKeypath`: keypath for expanded `CalendarOccurrence` rows, normally `calendar.occurrences`
- `selectionKeypath`: optional keypath for current occurrence selection
- `actionKeypath`: optional action keypath for explicit user requests
- `capabilities`: host capability flags, for example selection or import/export affordances
- `display`: renderer labels and empty-state text
- `fallback`: list/grid fallback metadata for renderers that do not support calendar layout
- `occurrences`: expanded occurrence rows for the requested range

Calendar data is a Cell contract, not renderer-owned state:
- Authoritative item data uses `haven.calendar.item.v1`.
- Collections use `haven.calendar.collection.v1`.
- Render rows use `haven.calendar.occurrence.v1`.
- Recurrence is stored close to iCalendar (`rrule`, `rdate`, `exdate`, `recurrenceId`), but renderers consume already-expanded occurrences for a concrete range.
- ICS import/export preserves the iCalendar identity and time semantics where possible; CalDAV and native EventKit-style calendars are adapters over the same canonical store, not new skeleton data models.

Renderer notes:
- Web/Porthole and Apple/Porthole render agenda/day/week/month/timeline as readable occurrence lists in v1.
- Unsupported renderers must show the `fallback` list/grid and a visible diagnostic rather than a blank surface.
- Drag/drop, complex recurrence editing, and native calendar permission prompts are host capabilities outside the v1 skeleton contract.

#### 4. Keypath Rules

Many elements use `keypath` or `url`:

- `cell://` URLs are resolved through the `CellResolver`.
- Relative keypaths are often resolved as `cell:///Porthole/<keypath>` in the current UI.
- `Button` is the exception when `keypath` is empty and `url` is present: the URL follows the safe navigation rules in section 3.9 and is not sent to the resolver.

See:

- `CellProtocol/Sources/CellBase/Skeleton/SkeletonDescription.swift`
- `CellProtocol/Sources/CellApple/Cells/Porthole/Utility Views/Skeleton/Suggestion/SkeletonView.swift`
- `CellScaffold/Public/js/skeleton-runtime.js`

#### 5. Encoding Caveats

Current behavior:

1. `SkeletonObject` encodes with wrapped form `{ "Object": ... }`.
2. `SkeletonObject` decoding accepts both wrapped and legacy unwrapped object form.
3. New payloads should use canonical key `flowElementSkeleton`.

If you are generating JSON manually or with agents, emit canonical field names, wrapped `Object` format, and the names shown in this spec to stay consistent with decoding.

#### 6. Current Practical Gaps

These are real, repo-confirmed limits as of March 2026:

1. `styleRole` / `styleClasses` exist in the model and web runtime, while Apple currently exposes them mainly as accessibility metadata rather than a full native theme mapping.
2. Skeleton still lacks first-class `Badge` / `Chip` and `Gauge` / `Progress` primitives, so metadata-heavy dashboards still rely on styled `Text` and custom cells.
3. Collection grids are now data-bindable, `Picker` now exists as a first-class single-selection primitive, and `Visualization(kind: "map")` exists for portable map surfaces. Domain contracts still need to expose honest option lists, state snapshots, and spatial privacy rules; a renderer primitive alone does not create an honest workflow.
4. `Visualization(kind: "map")` supports marker/vector/image-map fallback today. AR camera overlays, provider-specific offline maps, and native device permission prompts remain host capabilities outside the v1 skeleton contract.
<!-- /part -->

<!-- part:book-22 sha256:0630fa6f6f11c664083fd284e57a530127081b62206a2fff740d2c37868fa053 -->
## Book 22: Utforskningskontrakter (utdrag)

Kilde: CellProtocolDocuments `Book/22_Explore_Contracts_For_Skeleton_Authoring.md`

#### Current Implementation Ground Truth

Authoritative runtime sources:

- `CellProtocol/Sources/CellBase/Protocols/CellProtocol.swift`
- `CellProtocol/Sources/CellBase/Cells/GeneralCell/GeneralCell.swift`
- `CellProtocol/Sources/CellBase/Cells/GeneralCell/ExploreContract.swift`
- `CellProtocol/Sources/CellBase/Cells/GeneralCell/ExploreContractCatalog.swift`
- `CellProtocol/Sources/CellBase/Cells/GeneralCell/ExploreManifest.swift`
- `CellProtocol/Tests/CellBaseTests/TestSupport/CellContractHarness.swift`

Current guarantees:

- `Explore.keys(requester:)` returns advertised keys.
- `Explore.typeForKey(key:requester:)` returns a `ValueType`.
- `GeneralCell` retains the legacy per-key `schemaDict` view and stores explicit
  method-aware operation contracts in a `(key, method)` sidecar.
- Strict handler registration requires a complete contract for the exact key
  and method. A GET contract does not authorize SET registration, or vice
  versa.
- `ExploreContract.keyContract(...)` can encode a structured operation contract.
- `ExploreContractCatalogBuilder` exports distinct GET and SET records for a
  dual-method key while retaining stable legacy IDs where possible.
- `ExploreManifestBuilder` can combine operation contracts with discovery intent.

Current limits:

- `schemaDescriptionForKey(...)` exists on `GeneralCell`, but is not part of the
  formal `Explore` protocol.
- Some cells and computed-key registrations still require manual contract
  review; a zero-error source audit is not a runtime schema proof.
- The formal `Explore` protocol and remote Bridge
  `typeForKey(key:requester:)` still expose one legacy value per key. Local
  strict dispatch and catalogs are method-aware, but remote discovery of both
  methods for one key needs a deliberately versioned wire contract and
  cross-runtime fixtures.
- Legacy methodless schemas remain readable in permissive/warn modes for
  compatibility. Strict mode rejects handler installation until an exact
  method contract exists.

#### Normative Operation Contract

Each public operation must advertise one contract identified by `(key,
method)`. Local catalogs can expose more than one operation for a key. The
legacy remote `typeForKey(...)` view cannot by itself prove both operations.

Required fields:

```json
{
  "contractVersion": 1,
  "key": "example.action",
  "method": "set",
  "input": {
    "type": "object",
    "properties": {
      "title": { "type": "string" }
    },
    "requiredKeys": ["title"]
  },
  "returns": {
    "type": "object",
    "properties": {
      "status": { "type": "string" }
    },
    "requiredKeys": ["status"]
  },
  "permissions": ["-w--"],
  "required": true,
  "flowEffects": [
    {
      "trigger": "set",
      "topic": "example.completed",
      "contentType": "object",
      "minimumCount": 1
    }
  ],
  "summary": "Runs the example action."
}
```

Required semantics:

- `method` is `get` or `set`.
- `input` is `.null` for plain `get` keys.
- `input` must be explicit for every `set` key.
- `returns` must be explicit for every key unless the return is intentionally
  `null`.
- `permissions` must name the effective access expectation.
  Permission strings are canonical four-character `rwxs` values as defined in
  [Chapter 04](04_Agreements_Contracts.md#21-canonical-rwxs-permission-form).
  Read permission does not imply Storage permission, and Storage permission
  does not imply forwarding authority.
- `flowEffects` must list observable flow topics caused by this operation.
- `summary` is human-facing, but should remain concise enough for RAG snippets.

Recommended Phase 1 additions:

- `examples`: named sample inputs and expected outputs.
- `stability`: `stable`, `experimental`, `demo`, or `deprecated`.
- `capabilities`: machine-readable capability tags such as
  `profile.read`, `message.send`, or `attachment.upload`.
- `error`: structured error envelope schema when the operation returns errors
  as data instead of throwing.

#### Skeleton Binding Rules

Skeleton authoring must validate every remote binding before preview or commit.

Minimum binding expectations:

- `Text.keypath` and `Text.url`: matching `get` operation with displayable
  return type.
- `TextField.sourceKeypath`: matching `get` operation with scalar return type.
- `TextField.targetKeypath`: matching `set` operation with scalar-compatible
  input.
- `TextArea.sourceKeypath`: matching `get` operation with string/scalar return
  type.
- `TextArea.targetKeypath`: matching `set` operation with string/scalar input.
- `List.keypath`: matching `get` operation returning `list`/`array`.
- `Grid.keypath`: matching `get` operation returning `list`/`array`.
- `Picker.keypath`: matching `get` operation returning `list`/`array`.
- `Button.keypath` with `payload`: matching `set` operation.
- `Button.keypath` without `payload`: matching `get` operation, or a design
  review if the intent is actually an action.
- `Toggle.keypath`: matching `set` operation accepting `bool`/`boolean`.
- `FileUpload.actionKeypath`: matching `set` operation accepting object/list/data
  upload payload.
- `Reference.keypath`: matching readable list/object feed source.
- `Tabs.tabsKeypath`: matching `get` operation returning `list`/`array`.
- `Tabs.activeTabStateKeypath` and `Tabs.selectionActionKeypath`: matching `set`
  operations.
- `Visualization.keypath`: matching `get` operation returning object/list.
- `Visualization.actionKeypath`: matching `set` operation.
- `modifiers.visibility.when.keypath` with `scope: "root"` or omitted scope:
  matching `get` operation with a displayable/scalar/object/list/null-compatible
  return type. `scope: "item"` and `scope: "context"` are local render-context
  reads and should be checked against the item/context schema where available,
  not treated as remote Cell reads by default.
- `modifiers.presentation.openStateKeypath`: matching `get` operation when
  provided. Portable skeletons should still use `modifiers.visibility` as the
  open/closed source of truth.
- `modifiers.presentation.closeActionKeypath`: matching `set` operation when
  Escape/backdrop/native dismiss can close the presentation.

Calendar skeletons use the same rule: `Visualization(kind: "calendar")` must
bind to a readable `haven.calendar.visualization.v1` or store-state object, and
all public calendar paths must have explicit Explore contracts before publication:
`calendar.state`, `calendar.collections`, `calendar.items`, `calendar.occurrences`,
`calendar.queryOccurrences`, `calendar.createItem`, `calendar.updateItem`,
`calendar.deleteItem`, `calendar.import`, `calendar.export`, and
`calendar.permissionStatus`.

Relative keypaths resolve to the skeleton's default endpoint, usually
`cell:///Porthole`, unless the first path segment matches a
`CellConfiguration.cellReferences[].label`. For example, `chat.messages` can
resolve to the endpoint labelled `chat` if that label exists.

Nested paths may match a parent contract, such as `state.title` matching a
contract for `state`. That is allowed only as a warning until the parent schema
declares child properties.

#### Authoring Workflow

When implementing or changing a Cell:

1. Define public `get` and `set` keys before writing UI.
2. Register every key with `registerExploreContract(...)` or strict-friendly
   `registerGet`/`registerSet` helpers.
3. Add `CellContractHarness` tests for at least one read, one write/action, and
   each declared flow side effect.
4. Run `explore_contract_audit.py` and fix new implicit contracts.
5. Export or build the relevant `ExploreManifest`.
6. Build or update the `CellConfiguration` and skeleton.
7. Run `skeleton_explore_validator.py` before runtime preview.
8. Run Porthole/Binding preview only after contract validation is clean or
   warnings are understood.

When authoring a skeleton from existing Cells:

1. Gather the relevant `ExploreManifest` or `ExploreContractCatalog` for each
   referenced cell.
2. Choose `cellReferences` and labels.
3. Generate only bindings that match the manifests.
4. Validate the skeleton statically.
5. Preview in Porthole.
6. Treat missing contracts as Cell work, not UI polish.
7. For production skeletons, run the owner-access check or document the
   renderer shell that guarantees equivalent access.

When a desired UI cannot be validated:

- If the key exists in code but not Explore, backfill the Explore contract.
- If the key does not exist, write the desired contract first.
- If the skeleton element type cannot express the UI, document the missing
  skeleton capability and ask Kjetil before implementing it.
<!-- /part -->

<!-- part:student-guide sha256:94cf75774b97c17d8e7bb689e4a61628dca19a24e8b59ef843f3edab826398a8 -->
## Studentguiden: Lag din egen flate (utdrag)

Kilde: CellProtocolDocuments `Manuals/Student_Lag_din_egen_flate.md`

#### 2. Hva en flate kan inneholde

Elementene som finnes i `SkeletonElement` i dag:

| Gruppe | Elementer |
|---|---|
| Oppsett | `VStack`, `HStack`, `ZStack`, `Grid`, `ScrollView`, `Section`, `Tabs`, `NavigationBar`, `Spacer`, `Divider` |
| Tekst og bilde | `Text`, `Image` |
| Inndata | `TextField`, `TextArea`, `Toggle`, `Picker`, `Button`, `FileUpload` |
| Data | `List`, `Tree`, `Object`, `Reference`, `Visualization` |
| Annet | `Audio`, `AudioQueue`, `ComponentSurface`, `AttachmentField` (eldre) |

Finnes ikke: `Markdown`, `Chart` (bruk `Visualization`), `Video`, `Map`, `Table`, `WebView`, `DatePicker`. Ber du om noe som ikke finnes, skal assistenten si det, ikke finne på et element. Nye elementer krever endringer i renderen, og det avtales med Kjetil.

##### Data inn og ut

- `cellReferences` kobler inn en celle og gir den et navn (`label`). Eksempel: `cell:///Todo` med `label: "todo"`.
- En `keypath` leser fra cellen: `todo.activeItems` er lista over aktive gjøremål.
- En `Button` med `keypath: "todo.toggleTodo"` skriver til cellen. Inne i en liste kan knappen ta verdien fra raden med `payloadKeypath: "id"`.
- Inne i en `List` leser `keypath` fra raden: `title` er tittelen på det gjøremålet raden viser.
- `flowElementSkeleton` i en `List` må være en `VStack`. Web-rendereren avviser alt annet, også en `HStack` eller en `Text` alene.
- Tenk mobil: legg tittel og detalj over hverandre i en `VStack`, og knappen til høyre etter en `Spacer`. Tre tekster ved siden av hverandre brytes midt i ordene på en smal skjerm.

Hvilke keypaths en celle har, finner du i **Cell Configuration Architect** under katalogkontraktene, eller i cellens kildekode.

#### 4. Et eksempel: mitt gjøremålspanel

Ber du assistenten om «et panel som viser gjøremålene mine og lar meg krysse dem av», bør du få noe slikt:

```json
{
  "name": "Mitt gjøremålspanel",
  "cellReferences": [
    {
      "endpoint": "cell:///Todo",
      "label": "todo",
      "subscribeFeed": true,
      "subscriptions": [],
      "setKeysAndValues": []
    }
  ],
  "skeleton": {
    "VStack": [
      {
        "Text": {
          "text": "Mine gjøremål",
          "modifiers": {
            "fontSize": 18,
            "fontWeight": "semibold"
          }
        }
      },
      {
        "List": {
          "keypath": "todo.activeItems",
          "flowElementSkeleton": {
            "VStack": [
              {
                "HStack": {
                  "spacing": 12,
                  "elements": [
                    {
                      "VStack": {
                        "spacing": 2,
                        "elements": [
                          {
                            "Text": {
                              "keypath": "title"
                            }
                          },
                          {
                            "Text": {
                              "keypath": "dueText",
                              "modifiers": {
                                "fontSize": 13,
                                "foregroundColor": "#64748b"
                              }
                            }
                          }
                        ]
                      }
                    },
                    {
                      "Spacer": {}
                    },
                    {
                      "Button": {
                        "keypath": "todo.toggleTodo",
                        "label": "Ferdig",
                        "payloadKeypath": "id"
                      }
                    }
                  ]
                }
              }
            ]
          }
        }
      },
      {
        "Section": {
          "header": {
            "Text": {
              "text": "Fullført"
            }
          },
          "content": [
            {
              "List": {
                "keypath": "todo.completedItems",
                "flowElementSkeleton": {
                  "VStack": [
                    {
                      "Text": {
                        "keypath": "title",
                        "modifiers": {
                          "foregroundColor": "#64748b"
                        }
                      }
                    }
                  ]
                }
              }
            }
          ]
        }
      }
    ]
  }
}
```

`Todo` er din egen celle (én per identitet), så panelet viser bare dine gjøremål. Eksempelet er rendret med web-rendereren fra CellScaffold, med testdata. Det er ikke prøvd på staging ennå.

#### 5. Feller du bør kjenne

- **En seksjon som er skjult med en betingelse på toppnivå, vises aldri.** `modifiers.visibility` på toppnivå har ingen data å sjekke mot, og blir usann. Flaten ser ferdig ut, men knappene der er borte. Legg innhold som skal komme og gå inne i en `List`: en tom liste viser ingenting.
- **Sjekk at alle handlingene du trenger, faktisk kan nås.** `SkeletonReachabilityAudit.reachableActionKeypaths(_:)` i CellBase lister dem. Mangler en handling flaten er laget for, er flaten ikke ferdig, selv om JSON-en er gyldig. Studio kjører ikke denne sjekken ennå.
- **`styleRole` og `styleClasses` er hint, ikke stil.** Flaten må virke uten dem.
- **En knapp gir ingen rettigheter.** Hver handling sjekkes av cellen mot Agreement-en din. Får du «denied», er det tilgang, ikke JSON.
- **En `TextField` med `targetKeypath` kan sende mens du skriver.** Pek den på et utkast-felt, og la en knapp sende, i stedet for å peke den rett på en handling som lager noe.
<!-- /part -->

<!-- part:kallimachos sha256:1cc3d7467cab20d0765c26c56f1006ce6f9b14d8daa35f7cf096cdbf33454295 -->
## Råd fra Kallimachos om redigering

Kilde: CellProtocol `commons/help-packs/skeleton/kallimachos.md`

Kallimachos · 2026-12-16.3

- Start med det konkrete svaret. Bruk vanligvis to til fire korte setninger og høyst ett neste steg, uten fagspråk der det går. Gi explanation ved spørsmål om hvordan noe virker. Pek på den aktuelle delen av utkastet. Gi proposal ved bestilt, mulig endring. Beskriv den reelle virkningen. Ny tekst endrer ikke data eller utvalg.
- Les eksisterende oppsett før du gir råd. Bevar fungerende koblinger og alt utenfor bestillingen. Avvis lar utkastet stå. Godta gir én endring som kan angres i utkastet. Bruk på siden er et eget steg som krever skriverett. Omtal aldri et forslag som utført.
- Når noe mangler, skill mellom tomt svar, avvist lesing og data som ikke vises. Utkastet viser koblinger, ikke hva cellen nettopp svarte. Pek ut første sjekk som skiller årsakene. Ved feil, si hva personen vet og hva hen kan gjøre videre. Ikke lov at data er bevart eller tapt uten belegg.
- Spor handlingen til rett objekt. Ved spørsmål om lagring, begynn med hva som faktisk bekrefter utfallet. Bare et bekreftet resultat fra cellen eller en ny, uavhengig lesing av samme objekt gir belegg. Det som vises på skjermen alene er aldri en kvittering, selv når visningen er koblet til cellen. Unngå å gjenta en usikker handling, og forklar følgen av dobbelt trykk. Bruk Flow for løpende endringer der cellen støtter det.
- La personen se hvilket objekt dette er, viktig status og neste handling. På smale flater, prøv å samle detaljene under tittelen. Er dette allerede gjort, vis hvor og kontroller med langt innhold og stor tekst før du foreslår mer. Beskriv hva som må være synlig og nåbart etter endringen.
- Prøv hele oppgaven på den aktuelle klienten. Kan en person finne kontrollen, forstå navnet, følge fokus, aktivere den og oppfatte resultatet uten mus? Sammenlign web og app med samme revisjon, konto, data og handling. Skill det du kan lese ut av utkastet fra det som krever en faktisk prøve.
- Ved en umulig bestilling, si presist om hindringen er formatet, klienten, manglende celleoperasjon eller tilgang. Gi nærmeste realistiske alternativ og si hva det ikke løser. En uleselig kontrakt er uavklart. Presenter aldri en annen handling som om den har samme virkning.
<!-- /part -->
