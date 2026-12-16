#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
"""Builds the skeleton help pack from its canonical sources.

purpose://candidate.modellhjelp-skeleton.knowledge-pack
purpose://candidate.modellhjelp-skeleton.pack-follows-code

  build_pack.py --cpd <CellProtocolDocuments>    rebuild everything
  build_pack.py --check [--cpd <dir>]            fail if the outputs are stale

Without --cpd the CellProtocolDocuments parts are taken from the committed pack
and only their recorded hashes are kept; the CellProtocol parts and the element
list are always rebuilt from this checkout.
"""
import argparse, hashlib, json, re, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
PACK_MD = HERE / "skeleton-help-pack.v1.md"
SWIFT = ROOT / "Sources/CellBase/Skeleton/SkeletonHelpPack.generated.swift"
HEADING = re.compile(r"^(#{1,6})\s+(.*)$")


def element_names(manifest):
    src = (ROOT / manifest["elementSource"]).read_text(encoding="utf-8")
    block = re.search(r"static let knownElementNames: Set<String> = \[(.*?)\]", src, re.S)
    if not block:
        sys.exit("knownElementNames not found in " + manifest["elementSource"])
    names = re.findall(r'"([A-Za-z]+)"', block.group(1))
    return sorted(n for n in names if n != "Unsupported")


def strip_front_matter(text):
    if text.startswith("---\n"):
        end = text.find("\n---\n", 4)
        if end != -1:
            return text[end + 5:]
    return text


def split_sections(text):
    """[(level, title, lines)] with a level-0 preamble."""
    out, cur = [], (0, "", [])
    in_code = False
    for line in text.splitlines():
        if line.startswith("```"):
            in_code = not in_code
        m = None if in_code else HEADING.match(line)
        if m:
            out.append(cur)
            cur = (len(m.group(1)), m.group(2).strip(), [line])
        else:
            cur[2].append(line)
    out.append(cur)
    return out


def select(text, wanted=None, drop=None):
    secs = split_sections(text)
    keep, active_level, mode = [], None, None
    for level, title, lines in secs:
        if active_level is not None and level and level <= active_level:
            active_level, mode = None, None
        if active_level is None and level:
            if wanted is not None and any(title.startswith(w) for w in wanted):
                active_level, mode = level, "keep"
            elif drop and any(title.startswith(d) for d in drop):
                active_level, mode = level, "drop"
        if wanted is None:
            if mode != "drop":
                keep.extend(lines)
        elif mode == "keep":
            keep.extend(lines)
    if wanted is not None:
        found = [w for w in wanted if any(t.startswith(w) for _, t, _ in secs)]
        missing = sorted(set(wanted) - set(found))
        if missing:
            raise SystemExit("sections not found: " + ", ".join(missing))
    return "\n".join(keep).strip() + "\n"


def demote(text, by=2):
    lines, in_code = [], False
    for line in text.splitlines():
        if line.startswith("```"):
            in_code = not in_code
        m = None if in_code else HEADING.match(line)
        lines.append(("#" * min(6, len(m.group(1)) + by)) + " " + m.group(2) if m else line)
    return "\n".join(lines)


def committed_parts():
    """Part bodies from the committed pack, keyed by part id."""
    if not PACK_MD.exists():
        return {}
    parts, cur, buf = {}, None, []
    for line in PACK_MD.read_text(encoding="utf-8").splitlines():
        m = re.match(r"<!-- part:([a-z0-9-]+) sha256:([0-9a-f]+) -->", line)
        if m:
            if cur:
                parts[cur[0]] = (cur[1], "\n".join(buf))
            cur, buf = (m.group(1), m.group(2)), []
        elif line.startswith("<!-- /part -->"):
            if cur:
                parts[cur[0]] = (cur[1], "\n".join(buf))
            cur, buf = None, []
        elif cur:
            buf.append(line)
    return parts


def build(cpd):
    manifest = json.loads((HERE / "manifest.json").read_text(encoding="utf-8"))
    names = element_names(manifest)
    old = committed_parts()
    out = [f"# Kunnskapspakke for skeleton-hjelperen (v{manifest['version']})", "",
           manifest["description"], "",
           "Denne fila er generert av `commons/help-packs/skeleton/build_pack.py`. Ikke rediger den for hånd; rediger kildene.", "",
           "## Elementer som finnes i skeleton-formatet", "",
           "Lest fra koden (`" + manifest["elementSource"] + "`). Bare disse kan brukes. Alt annet vises ikke.", "",
           ", ".join(f"`{n}`" for n in names), ""]
    sources = []
    for part in manifest["parts"]:
        if part["repo"] == "CellProtocol":
            raw = (ROOT / part["path"]).read_text(encoding="utf-8")
        elif cpd:
            raw = (Path(cpd) / part["path"]).read_text(encoding="utf-8")
        else:
            raw = None
        if raw is not None:
            digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()
            text = strip_front_matter(raw) if part.get("stripFrontMatter") else raw
            body = demote(select(text, part.get("sections"), part.get("dropSections")))
        else:
            if part["id"] not in old:
                raise SystemExit(f"{part['id']}: needs --cpd (no committed copy)")
            digest, chunk = old[part["id"]]
            sources.append({"id": part["id"], "repo": part["repo"], "path": part["path"], "sha256": digest})
            out += [f"<!-- part:{part['id']} sha256:{digest} -->", chunk, "<!-- /part -->", ""]
            continue
        sources.append({"id": part["id"], "repo": part["repo"], "path": part["path"], "sha256": digest})
        out += [f"<!-- part:{part['id']} sha256:{digest} -->", f"## {part['title']}", "",
                f"Kilde: {part['repo']} `{part['path']}`", "", body.strip(), "<!-- /part -->", ""]
    md = "\n".join(out).rstrip() + "\n"
    return manifest, names, sources, md


def swift_source(manifest, names, sources, md):
    hashes = 1
    while ('"' + "#" * hashes) in md or ("\\" + "#" * hashes) in md:
        hashes += 1
    h = "#" * hashes
    src_lines = ",\n".join(
        f'        .init(id: "{s["id"]}", repo: "{s["repo"]}", path: "{s["path"]}", sha256: "{s["sha256"]}")' for s in sources)
    return f'''// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
//
// GENERATED by commons/help-packs/skeleton/build_pack.py — do not edit.
// purpose://candidate.modellhjelp-skeleton.knowledge-pack

/// What the skeleton helper knows: the skeleton skill and enough HAVEN to give
/// sound advice, built from the canonical sources listed in `sources`. The
/// same text is `commons/help-packs/skeleton/skeleton-help-pack.v1.md`, so
/// Python and Go hosts read the file and get the same pack.
public enum SkeletonHelpPack {{
    public struct Source: Equatable, Sendable {{
        public let id: String
        public let repo: String
        public let path: String
        public let sha256: String
    }}

    public static let id = "{manifest["id"]}"
    public static let version = {manifest["version"]}

    /// Element names the format has, read from `SkeletonConfigurationCheck.knownElementNames`.
    public static let elementNames: [String] = [{", ".join(f'"{n}"' for n in names)}]

    public static let sources: [Source] = [
{src_lines}
    ]

    public static let text: String = {h}"""
{md}"""{h}
}}
'''


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cpd", help="path to a CellProtocolDocuments checkout")
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()
    manifest, names, sources, md = build(a.cpd)
    swift = swift_source(manifest, names, sources, md)
    if a.check:
        stale = [str(p.relative_to(ROOT)) for p, want in ((PACK_MD, md), (SWIFT, swift))
                 if not p.exists() or p.read_text(encoding="utf-8") != want]
        if stale:
            print("stale: " + ", ".join(stale) + " — run build_pack.py" + (" --cpd …" if not a.cpd else ""))
            return 1
        print(f"ok: {len(sources)} parts, {len(names)} elements, {len(md.encode())} bytes")
        return 0
    PACK_MD.write_text(md, encoding="utf-8")
    SWIFT.write_text(swift, encoding="utf-8")
    print(f"wrote {PACK_MD.relative_to(ROOT)} ({len(md.encode())} bytes) and {SWIFT.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
