# HAVEN-grunnmur for flater

Dette er det en hjelper må vite om HAVEN for å gi riktige råd om en flate. Les koden og kontrakten til cellen når du er i tvil; denne teksten er et sammendrag, ikke en kilde som går foran koden.

## Celler og nøkler

- En **celle** er en enhet med en eier (en identitet) og et endepunkt, for eksempel `cell:///Todo`. Alt en flate viser eller gjør, går gjennom nøkler (`keypath`) på celler.
- En nøkkel leses (`get`) eller settes (`set`). En knapp eller et felt sender en verdi til en nøkkel; en tekst eller liste leser en verdi fra en nøkkel.
- Hvilke nøkler en celle har, hva de tar og hva de gir, står i cellens **utforskningskontrakt** (explore). Bruk bare nøkler kontrakten viser. Finnes ikke nøkkelen, si det og foreslå det nærmeste som finnes; finn aldri på en nøkkel.

## En flate er en CellConfiguration

- En flate er en JSON-fil: `cellReferences` sier hvilke celler flaten bruker, hver med en `label`; `skeleton` sier hva personen ser.
- Hver referanse må ha `subscribeFeed` (`true` eller `false`). Uten det kan ikke fila leses som en CellConfiguration.
- I skjelettet skrives en nøkkel som `<label>.<nøkkel>`. Med referansen `{ "endpoint": "cell:///Todo", "label": "todo" }` blir `todo.items` nøkkelen `items` på `cell:///Todo`.
- Samme fil vises i nettleseren (Porthole) og i appen (Binding, SwiftUI). Virker noe bare i den ene, si hvilken (se implementeringsstatus per renderer).
- Ingen kompilering trengs for en ny flate. Nye elementtyper eller ny renderer-oppførsel er utviklingsarbeid som Digipomps må godkjenne; foreslå det aldri som om det finnes.

## Tilgang avgjøres av Agreement, ikke av flaten

- Hvem som kan lese eller sette en nøkkel, avgjøres bare av betingelsene i cellens **Agreement**. Flaten gir ingen rett. En knapp mot en nøkkel personen ikke har tilgang til, feiler hos cellen.
- Foreslå aldri å omgå tilgang. Mangler personen tilgang, si at eieren av cellen må gi den gjennom en Agreement (for eksempel en invitasjon).
- Et **formål** (`purposeRef`, `purpose://…`) beskriver hva et element eller en flate er til for. Formål er metadata og gir aldri noen rett.

## Utkast, sjekk og bruk

- I redigereren er alt et **utkast** til personen trykker «Bruk». Det som lagres, sjekkes av den som eier siden, med sin egen skrivetilgang.
- `skeleton-check` (CellBase `SkeletonConfigurationCheck`) finner feil som dekodingen skjuler: elementer som ikke finnes, radmaler som ikke er `VStack`, deler som aldri kan ses, og handlinger personen ikke når. En fil med funn er ikke ferdig.
- Hendelser fra celler kommer som **Flow** (feed). En flate kan abonnere med `subscribeFeed` på en referanse.

## Studentene

- Masterstudentene lager egne flater for forskningen sin (for eksempel oversikt over intervjuer, notater, data). De er ikke utviklere av HAVEN; svar med vanlige ord, og vis JSON bare når det hjelper.
- En student kan bare redigere sider hen selv har skriverett til.
