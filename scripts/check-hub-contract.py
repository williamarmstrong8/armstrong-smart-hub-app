#!/usr/bin/env python3
"""Checks the app's Swift against the hub's contract (contracts/hub-contract.json in the hub repo).

The hub writes that file from its zod schemas (`npm run contract` there), so when the hub renames a
tool, moves one between the phone and the Pi, or changes a card the wall decodes, this fails here
before a build goes to the wall instead of after.

What it checks:
- Every Jarvis tool name the Swift lists by hand (LocalJarvis.localTools and its run switch, the
  notch's skip list and labels) is a tool the hub still has.
- Every tool the hub says runs on the phone is in LocalJarvis.localTools, or the wall would send it
  to the Pi, which only answers "that runs on the iPhone".
- Every card the hub sends (contract views) has a case in VoiceView.Kind, and the Swift models it
  decodes into (VoiceModels.swift) match the hub's shapes: each non-optional field is one the hub
  always sends, never null, with a matching JSON type.

  python3 scripts/check-hub-contract.py                 against ../Armstrong-Smart-Hub
  HUB_CONTRACT=/path/to/hub-contract.json python3 scripts/check-hub-contract.py
"""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "Armstrong-Smart-Hub-App"
LOCAL_JARVIS = APP / "Core/Local/LocalJarvis.swift"
VOICE_MODELS = APP / "Features/Voice/VoiceModels.swift"
NOTCH_CHAT = ROOT / "desktop/Notch/JarvisChat.swift"

# Hub shape name -> the Swift type the wall decodes it into.
SHAPES = {
    "LightTile": "LightTile",
    "MovieCard": "MovieCardData",
    "AppChangeCard": "AppChangeCardData",
}
ENUMS = {"MovieStage": "MovieStage"}


def contract_path() -> Path:
    if os.environ.get("HUB_CONTRACT"):
        return Path(os.environ["HUB_CONTRACT"]).expanduser()
    for hub in (ROOT.parent / "Armstrong-Smart-Hub", Path.home() / "Armstrong-Smart-Hub"):
        if (hub / "contracts/hub-contract.json").exists():
            return hub / "contracts/hub-contract.json"
    sys.exit("No hub contract found. Set HUB_CONTRACT, or check out the hub next to this repo and run `npm run contract` there.")


# MARK: Swift parsing (just enough for these files)


def block_after(source: str, start: int) -> str:
    """The text inside the brackets or braces that open at or after `start`."""
    i = min(x for x in (source.find("[", start), source.find("{", start)) if x != -1)
    opener = source[i]
    closer = "]" if opener == "[" else "}"
    depth = 0
    for j in range(i, len(source)):
        if source[j] == opener:
            depth += 1
        elif source[j] == closer:
            depth -= 1
            if depth == 0:
                return source[i + 1 : j]
    raise ValueError("unbalanced")


def strings_in(text: str) -> set[str]:
    return set(re.findall(r'"([A-Za-z][A-Za-z0-9]*)"', text))


def case_strings(text: str) -> set[str]:
    names: set[str] = set()
    for line in re.findall(r"^\s*case ([^:\n]+):", text, re.M):
        names |= strings_in(line)
    return names


def function_body(source: str, name: str) -> str:
    m = re.search(rf"func {name}\(", source)
    if not m:
        raise SystemExit(f"Couldn't find func {name} in the Swift.")
    return block_after(source, source.find("{", m.end()))


def swift_struct(source: str, name: str) -> dict[str, str]:
    """`let`/`var` stored properties at the struct's own level: name -> Swift type."""
    m = re.search(rf"\bstruct {name}\b[^{{]*\{{", source)
    if not m:
        raise SystemExit(f"Couldn't find struct {name} in the Swift.")
    body = block_after(source, m.end() - 1)
    fields: dict[str, str] = {}
    depth = 0
    for line in body.splitlines():
        if depth == 0:
            fm = re.match(r"\s*(?:public |private\(set\) |)(?:let|var) (\w+): ([^=\n{]+?)\s*(?:=.*)?$", line)
            if fm and not line.strip().startswith("//"):
                fields[fm.group(1)] = fm.group(2).strip()
        depth += line.count("{") - line.count("}")
    return fields


def swift_enum_cases(source: str, name: str) -> set[str]:
    m = re.search(rf"\benum {name}\b[^{{]*\{{", source)
    if not m:
        raise SystemExit(f"Couldn't find enum {name} in the Swift.")
    body = block_after(source, m.end() - 1)
    cases: set[str] = set()
    for line in re.findall(r"^\s*case ([^\n{]+)", body, re.M):
        cases |= {c.strip().split("(")[0].split("=")[0].strip() for c in line.split(",")}
    return {c for c in cases if c}


# MARK: Comparing a Swift model with a JSON schema


def json_types(schema: dict) -> tuple[set[str], bool]:
    """The JSON types a schema allows, and whether null is one of them."""
    options = schema.get("anyOf") or schema.get("oneOf") or [schema]
    types: set[str] = set()
    for o in options:
        t = o.get("type")
        if isinstance(t, list):
            types |= set(t)
        elif t:
            types.add(t)
        elif "enum" in o or "const" in o:
            types.add("string")
    return types - {"null"}, "null" in types


SWIFT_JSON = {"String": {"string"}, "Int": {"integer"}, "Double": {"number", "integer"}, "Bool": {"boolean"}}


def compare(source: str, swift: str, schema: dict, path: str, problems: list[str], nested_in: str | None = None) -> None:
    fields = swift_struct(source if nested_in is None else nested_source(source, nested_in), swift)
    props: dict = schema.get("properties", {})
    required = set(schema.get("required", []))
    for name, typ in fields.items():
        where = f"{path}.{name}"
        optional = typ.endswith("?")
        base = typ.rstrip("?")
        if name not in props:
            problems.append(f"{where}: the Swift reads it ({typ}) but the hub doesn't send it.")
            continue
        types, nullable = json_types(props[name])
        if not optional and (name not in required or nullable):
            problems.append(f"{where}: the Swift needs it ({typ}) but the hub can leave it out or send null. Make it optional.")
        if base.startswith("[") and base.endswith("]"):
            if "array" not in types:
                problems.append(f"{where}: the Swift reads an array, the hub sends {sorted(types)}.")
            inner = base[1:-1]
            if inner in SWIFT_JSON:
                items = next((o for o in props[name].get("anyOf", [props[name]]) if o.get("type") == "array"), {})
                item_types: set[str] = set()
                for it in items.get("prefixItems", []) + ([items["items"]] if isinstance(items.get("items"), dict) else []):
                    item_types |= json_types(it)[0]
                if item_types and not item_types <= SWIFT_JSON[inner]:
                    problems.append(f"{where}: the Swift reads [{inner}], the hub sends items of {sorted(item_types)}.")
        elif base in SWIFT_JSON:
            if not types <= SWIFT_JSON[base]:
                problems.append(f"{where}: the Swift reads {base}, the hub sends {sorted(types)}.")
        elif "object" in types:
            obj = next(o for o in props[name].get("anyOf", [props[name]]) if o.get("type") == "object")
            compare(source, base, obj, where, problems, nested_in=swift if nested_in is None else nested_in)
        # Anything else (a Swift enum or a type of its own) is checked where it's named in ENUMS.


def nested_source(source: str, outer: str) -> str:
    m = re.search(rf"\bstruct {outer}\b[^{{]*\{{", source)
    return block_after(source, m.end() - 1) if m else source


# MARK: Main


def main() -> int:
    contract = json.loads(contract_path().read_text())
    voice_tools: dict = contract["voiceTools"]
    known = set(voice_tools)
    problems: list[str] = []

    jarvis = LOCAL_JARVIS.read_text()
    local_tools = strings_in(block_after(jarvis, jarvis.index("static let localTools")))
    run_cases = case_strings(function_body(jarvis, "run"))
    for name in sorted((local_tools | run_cases) - known):
        problems.append(f"LocalJarvis.swift names a tool the hub doesn't have: {name}")
    for name in sorted(n for n, t in voice_tools.items() if t["runsOn"] == "phone" and n not in local_tools):
        problems.append(f"The hub says {name} runs on the phone, but LocalJarvis.localTools doesn't have it: the wall would send it to the Pi.")

    if NOTCH_CHAT.exists():
        notch = NOTCH_CHAT.read_text()
        named = strings_in(block_after(notch, notch.index("static let skipped"))) | case_strings(function_body(notch, "label"))
        for name in sorted(named - known):
            problems.append(f"desktop/Notch/JarvisChat.swift names a tool the hub doesn't have: {name}")

    models = VOICE_MODELS.read_text()
    kinds = swift_enum_cases(models[models.index("enum VoiceView") :], "Kind")
    for kind in sorted(set(contract["views"]) - kinds):
        problems.append(f"The hub sends a {kind} card, but VoiceView.Kind has no case for it.")
    for hub_name, swift_name in SHAPES.items():
        compare(models, swift_name, contract["shapes"][hub_name], swift_name, problems)
    for hub_name, swift_name in ENUMS.items():
        missing = set(contract["shapes"][hub_name].get("enum", [])) - swift_enum_cases(models, swift_name)
        for case in sorted(missing):
            problems.append(f"The hub can send {hub_name} {case}, but the Swift enum {swift_name} has no case for it.")

    if problems:
        print(f"The app doesn't match the hub's contract ({len(problems)}):")
        for p in problems:
            print(f"- {p}")
        return 1
    print(f"The app matches the hub's contract: {len(known)} voice tools, {len(contract['views'])} cards.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
