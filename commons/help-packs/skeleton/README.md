# Redaksjonsutdrag fra Kallimachos

Kallimachos forvalter de korte rådene og kildevalget i
`Kallimachos/Skills/registry/helper.json` under HAVEN-roten. Hver regel viser
til kort i `skeleton.json`. Utdraget i `kallimachos.md` følger denne
CellProtocol-revisjonen og krever ingen tilgang til registeret ved kjøring.
Eksterne skilltekster, verktøy og prøvefasit skal ikke følge med.

Fra HAVEN-roten settes CP til valgt CellProtocol-arbeidskopi. Kontroller
først avvik uten å skrive. Etter redaksjonell gjennomgang kan man eksportere.

```sh
python3 -B Kallimachos/Skills/registry/export_helper.py --cp "$CP"
python3 -B Kallimachos/Skills/registry/export_helper.py --cp "$CP" --write
python3 -B "$CP/commons/help-packs/skeleton/build_pack.py"
python3 -B "$CP/commons/help-packs/skeleton/build_pack.py" --check
```

Uten `--cpd` beholder generatoren de tidligere dokumentutdragene. Bruk
`--check --cpd "$CPD"` med tilsvarende dokumentrevisjon for en uavhengig
kontroll. Se gjennom differansen i manifest, utdrag, Markdown og generert
Swift. Formatet er fortsatt v1. Kildeavtrykket skiller utgavene fra hverandre.

Sammenlign modellen med og uten utdraget på samme utkast, kontrakt og
spørsmål. Mål om personen får riktig forklaring eller endring og om rådet
faktisk kan etterprøves. Modellprøver alene viser ikke at editoren, klienten
eller en utrullet tjeneste bruker kandidaten.
