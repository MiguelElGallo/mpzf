"""Validate expected state and change images independently of dbt."""

import json
import re
import tomllib
from decimal import Decimal
from itertools import groupby
from pathlib import Path

ROOT = Path(__file__).resolve().parent
FIXTURES = ROOT / "fixtures"
EXPECTED = ROOT / "expected"
OBJECTS = ("order_lines", "line_notes")


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def equal(actual, expected, where):
    require(actual == expected, f"{where}\nexpected {expected!r}\nreceived {actual!r}")


def equal_json(actual, expected, where):
    # Distinguish JSON numbers, booleans and strings in structured comparisons.
    equal(
        json.dumps(actual, sort_keys=True), json.dumps(expected, sort_keys=True), where
    )


def unique_fields(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, f"duplicate output or fixture field: {key}")
        result[key] = value
    return result


def parse_lines(text):
    lines = text.removesuffix("\n").split("\n") if text else []
    return [json.loads(line, object_pairs_hook=unique_fields) for line in lines]


def rows(path):
    return parse_lines(path.read_text(encoding="utf-8"))


def manifest(name):
    return tomllib.loads((FIXTURES / f"{name}.toml").read_text(encoding="utf-8"))


def input_path(name, seq):
    return FIXTURES / f"{name}.r{seq}.ndjson"


def key(row):
    return row["order_id"], row["line_no"]


def image_identity(event):
    return event["seq"], event["row"]


def check_image_groups(events):
    for identity, group in groupby(events, key=image_identity):
        images = list(group)
        shape = [event["image"] for event in images]
        require(
            shape in (["new"], ["delete"], ["before", "after"]),
            f"invalid image group {identity}: {shape}",
        )
        if shape == ["before", "after"]:
            require(
                images[0]["data"] != images[1]["data"],
                f"unchanged row emitted update images at {identity}",
            )
        require(
            len({key(event["data"]) for event in images}) == 1,
            f"mixed keys at {identity}",
        )


def footer(name, seq):
    return {"type": "checkpoint", "cursor": f"{name}@{seq}"}


def stream(name, after, through):
    full = rows(EXPECTED / f"{name}.delta.ndjson")
    return [e for e in full[:-1] if after < e["seq"] <= through] + [
        footer(name, through)
    ]


def replay(events):
    state = {}
    for event in events:
        if event["type"] == "checkpoint":
            continue
        data, kind = event["data"], event["image"]
        row_key = key(data)
        if kind in ("before", "delete"):
            equal_json(state[row_key], data, f"old image at {event}")
        if kind == "new":
            require(row_key not in state, f"duplicate new image at {event}")
        if kind in ("new", "after"):
            state[row_key] = data
        elif kind == "delete":
            del state[row_key]
        else:
            equal(kind, "before", "image kind")
    return sorted(state.values(), key=key)


def request_count(name):
    return len(list(FIXTURES.glob(f"{name}.r*.ndjson")))


def check_fixtures():
    """Compare input-derived state with replay of independently written expected images."""
    for name in OBJECTS:
        count = request_count(name)
        contract = manifest(name)
        equal(contract["name"], name, "manifest object")
        equal(contract["primary_key"], ["order_id", "line_no"], "fixture key")
        columns = contract["columns"]
        state = {}
        for seq in range(1, count + 1):
            batch = rows(input_path(name, seq))
            winners = {}
            for ordinal, record in enumerate(batch, 1):
                data = record["data"].copy()
                row_key = key(data)
                winners[row_key] = ordinal
                if record["op"] == "delete":
                    equal(set(data), set(contract["primary_key"]), "delete fields")
                    state.pop(row_key, None)
                    continue
                equal(record["op"], "upsert", "operation")
                equal(set(data), {c["name"] for c in columns}, "upsert fields")
                for column in columns:
                    fixed = re.fullmatch(r"decimal\((\d+),(\d+)\)", column["type"])
                    if fixed and data[column["name"]] is not None:
                        value = Decimal(data[column["name"]])
                        data[column["name"]] = format(value, f".{fixed[2]}f")
                state[row_key] = data
            actual = stream(name, seq - 1, seq)[:-1]
            positions = []
            for event in actual:
                equal(event["object"], name, "delta object")
                equal(event["row"], winners[key(event["data"])], "winning input row")
                equal(event["part"], int(event["image"] == "after"), "image position")
                positions.append((event["row"], event["part"]))
            equal(positions, sorted(set(positions)), "strict image order")
            check_image_groups(actual)
            equal_json(
                replay(stream(name, 0, seq)),
                sorted(state.values(), key=key),
                f"{name} through {seq}",
            )
        full = rows(EXPECTED / f"{name}.delta.ndjson")
        equal_json(full, stream(name, 0, count), "complete golden stream")
        equal_json(
            replay(full),
            rows(EXPECTED / f"{name}.active.ndjson"),
            "final active golden",
        )
        print(
            f"{name}: {count} requests, {len(full) - 1} ordered images, {len(state)} final rows"
        )
