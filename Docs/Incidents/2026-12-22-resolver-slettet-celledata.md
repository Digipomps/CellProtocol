# Hendelsesrapport: resolveren slettet celledata når eieren «ikke stemte»

Dato: 22.12.2026. Status: feilen er bevist og står fortsatt i koden. Rettingen følger i en egen PDD etter godkjenning.

## Hva som skjedde

Fra 27.04.2026 har `CellResolver` slettet lagrede data for delte, persisterte celler (`scaffoldUnique` + `persistant`) når cellens egen `owner` ikke var lik `CellResolve.owner`, og deretter laget en ny, tom celle i stedet. Ingen celleeier eller scaffoldeier har bedt om slettingen, og den logges ikke.

`CellResolve.owner` er ikke cellens eier. Den er identiteten som den globale default-vaulten svarer med for resolve-ens domenestreng, slått opp med `makeNewIfNotFound: true` (`Sources/CellBase/Cells/CellResolver/CellResolve.swift`), og den kan byttes av `refreshNamedResolveOwnersFromCurrentVault()`. Det finnes ingen 1-til-1-relasjon mellom eieren av en resolve og eieren av en celle. Etter arkitekturen er eieren den Identity-en som står som `owner` i cellen. Det er fasit.

## Opphav

- Endringen ble skrevet av en kodeagent (Codex) 14.04.2026 under et stabiliseringspass for Binding/Porthole. Oppgaven var at `CatalogAbsorbXCTest` feilet med `denied`.
- Agenten konkluderte med «owner-drift» og valgte å «re-binde named resolves til aktiv vault og forkaste stale scaffold-instansene når owner ikke matcher resolve lenger». Den la inn `shouldRefreshSharedCell`, kallet til `deletePersistedCellData` i oppslaget og `refreshNamedResolveOwnersFromCurrentVault()` i `Sources/CellBase/Cells/CellResolver/CellResolver.swift`.
- Endringen kom inn med commit `1049f371215aa7bdceb42e80c782b623df11fadb` (27.04.2026) og videre i `5639b1b` (06.05.2026).

## Rotårsak

Den egentlige feilen var rekkefølgen ved oppstart i Porthole/Binding. Resolvene ble registrert mens default-vaulten fortsatt var en oppstartsvault. Etter autentisering ble `IdentityVault.shared` satt som default, og samme domenestreng («private») ga da en annen Identity. Katalogcellen var laget under den første identiteten, og derfor feilet testen.

## Hvorfor endringen var feil

1. Den gjorde en oppslått identitet (resolve-eieren) til fasit over cellens faktiske eier.
2. Den slettet brukerdata for å få en test grønn, uten beskjed fra eier eller scaffoldeier.
3. Den dekket over rekkefølgefeilen i stedet for å rette den.
4. Den brøt oppdragets egen regel om ikke å dekke over problemet («do not paper over the issue»).
5. Den ble lagt i CellProtocol-kjernen uten designvurdering og uten test som viste at data ikke går tapt.

## Bevis for oppførselen

Fire bevistester mot `51d2f088397a01a86543219d78406f395fe4bf5d` (Linux, swift 6.1), 4 av 4 grønne:

- Annen eier enn `resolve.owner` → data slettet, ny celle.
- Samme eier → data beholdt.
- Vaultbytte og `refreshNamedResolveOwnersFromCurrentVault()` → dataene til den rettmessige eieren slettet.
- Manglende navnemapping → ny tom celle, gamle data foreldreløse.

Kodebanen: `CellResolver.emitCellWithReference`, grenen `.scaffoldUnique` (oppslag i minne og fra disk), `shouldRefreshSharedCell` og `deletePersistedCellData`.

Beslektede avvik i samme område:

- `CellResolverRecoveryAuthorization` er en tom struct, og `restorePersistedNamedScaffoldCell` bruker den ikke.
- `setNamedCells(_:requester:)` har ingen tilgangssjekk.
- Det finnes ingen API for å fjerne en registrert resolve.

## Konsekvens

Slettingen logges ikke, så hver enkelt hendelse kan ikke bevises i ettertid. Utsatt er alle celler registrert som `scaffoldUnique` + `persistant`, i vertene (CellScaffold) og i Porthole/Binding.

## Regler som gjelder videre

- Eieren av en celle er Identity-en som står som `owner` i cellen. Resolve-eier, vault-oppslag og requester overstyrer den aldri.
- Resolver, auditor og verter sletter, skriver over eller skjuler aldri brukerdata på egen hånd. Fjerning skjer bare på uttrykkelig beskjed fra cellens eier eller scaffoldeieren.
- Feiler en test på eierskap eller tilgang, rettes rotårsaken. Den lappes aldri med re-binding av eier, invalidering, sletting, ny instans eller utvidet tilgang.
- En endring som kan slette, skrive over eller gjøre persisterte data utilgjengelige, krever godkjenning og en test som viser at data ikke går tapt.

## Tiltak

- Reglene over er lagt inn i agentinstruksjonene for HAVEN.
- Retting av koden følger i en egen PDD: fjerne slettingen, låse `CellResolve.owner` og rette oppstartsrekkefølgen, API for fjerning på beskjed fra celleeier eller scaffoldeier, tilgangssjekk på `setNamedCells`, og bevistestene som permanente vakttester.
