"""Exercise the mpzf package from a separate dbt 2 project and warehouse connection."""

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
import tempfile
from decimal import Decimal
from pathlib import Path

from delta_checks import verify_delta_values
from integrity_checks import verify_partial_restore
from validate_fixtures import (
    EXPECTED,
    FIXTURES,
    OBJECTS,
    check_fixtures,
    equal_json,
    footer,
    manifest,
    rows,
    stream,
    unique_fields,
)

REPO = Path(__file__).resolve().parents[2]
HELPERS = REPO / "tests" / "dbt-native" / "helpers.sql"
STAGE = "_mpzf_native_test_stage"


def safe_dbt_detail(output):
    diagnostics = (
        "SQL compilation error",
        "does not exist or not authorized",
        "invalid identifier",
        "unknown function",
        "invalid staged record",
        "stage ordinals must be unique",
        "after earlier pending request",
        "request content differs",
        "request input is still being written",
        "request parts or rows differ from expected totals",
        "part content differs",
        "part must follow the preceding committed part",
        "request was created by mpzf_",
        "request input is already complete",
        "resolves to a reserved physical relation name",
        "The native acceptance target must be an empty test schema",
    )
    categories = [item for item in diagnostics if item.lower() in output.lower()]
    return f" diagnostic categories: {categories}" if categories else ""


class Dbt:
    def __init__(self, executable, project, profile, target, profiles_dir, local):
        self.executable = executable
        self.project = project
        self.local = local
        self.options = ["--project-dir", str(project)]
        if target:
            self.options.extend(["--target", target])
        if profiles_dir:
            self.options.extend(["--profiles-dir", str(profiles_dir)])
        self.project.joinpath("dbt_project.yml").write_text(
            json.dumps(
                {
                    "name": "mpzf_native_tests",
                    "version": "1.0",
                    "config-version": 2,
                    "profile": profile,
                    "vars": {
                        "mpzf_adsos": {
                            name: {
                                k: v for k, v in manifest(name).items() if k != "name"
                            }
                            for name in OBJECTS
                        }
                    },
                }
            ),
            encoding="utf-8",
        )
        self.project.joinpath("packages.yml").write_text(
            f"packages:\n  - local: {json.dumps(str(REPO))}\n", encoding="utf-8"
        )
        self.project.joinpath("macros").mkdir()
        shutil.copyfile(HELPERS, self.project / "macros" / "helpers.sql")

    def execute(self, command, label, expected_error=None):
        completed = subprocess.run(
            command,
            cwd=self.project,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            encoding="utf-8",
            errors="replace",
            timeout=120,
            check=False,
        )
        output = completed.stdout
        if expected_error is not None:
            required = (
                ("MPZF_INPUT ", expected_error)
                if isinstance(expected_error, str)
                else expected_error
            )
            if completed.returncode != 0 and all(part in output for part in required):
                return []
        elif completed.returncode == 0:
            marker = "MPZF_RESULT "
            return [
                json.loads(line.split(marker, 1)[1], object_pairs_hook=unique_fields)
                for line in output.splitlines()
                if marker in line
            ]
        codes = sorted(set(re.findall(r"\bdbt\d+\b", output)))
        detail = f"\n{output}" if self.local else safe_dbt_detail(output)
        raise AssertionError(
            f"{label} exited {completed.returncode}. "
            f"Expected {expected_error or 'success'}. dbt codes: {codes}{detail}"
        )

    def run(self, *args, expected_error=None):
        return self.execute(
            [
                self.executable,
                *args,
                *self.options,
                "--log-format",
                "text",
                "--no-version-check",
                "--no-send-anonymous-usage-stats",
            ],
            " ".join(args[:2]),
            expected_error,
        )

    def operation(self, name, args=None, *, expected_error=None):
        return self.run(
            "run-operation",
            name,
            "--args",
            json.dumps(args or {}),
            expected_error=expected_error,
        )

    def generate(self, name, *, expected_error=None):
        self.execute(
            [
                sys.executable,
                str(REPO / "scripts" / "generate_adso.py"),
                name,
                "--dbt",
                self.executable,
                *self.options,
            ],
            f"generate {name}",
            expected_error,
        )
        folder = self.project / "models" / "adsos" / name
        expected = ["_adso.yml"] + [
            f"{name}__{suffix}_view.sql"
            for suffix in ("active", "change_log", "inbound")
        ]
        equal_json(
            sorted(file.name for file in folder.iterdir()), expected, "generated files"
        )
        return {
            file.name: file.read_text(encoding="utf-8") for file in folder.iterdir()
        }

    def build(self, name=None, *, full_refresh=False, expected_error=None):
        args = ["build", "--write-json"]
        if name is not None:
            args.extend(["--select", f"tag:mpzf_adso_{name}"])
        if full_refresh:
            args.append("--full-refresh")
        self.run(*args, expected_error=expected_error)

    def verify_dependencies(self, name):
        manifest_path = self.project / "target" / "manifest.json"
        graph = json.loads(manifest_path.read_text(encoding="utf-8"))
        prefix = "model.mpzf_native_tests."
        for suffix in ("active", "change_log", "inbound"):
            view = graph["nodes"][f"{prefix}{name}__{suffix}_view"]
            source = f"source.mpzf_native_tests.mpzf_{name}.{suffix}"
            sources = [source]
            if suffix == "change_log":
                sources.append("source.mpzf.mpzf_request_catalog.requests")
            equal_json(
                sorted(view["depends_on"]["nodes"]),
                sorted(sources),
                f"{suffix} view sources",
            )
        consumer = graph["nodes"][f"{prefix}{name}__active_consumer"]
        equal_json(
            consumer["depends_on"]["nodes"],
            [f"{prefix}{name}__active_view"],
            "consumer ref",
        )

    def add_consumers(self, name):
        models = self.project / "models"
        config = "{{ config(materialized='view', tags=['mpzf_adso_" + name + "']) }}\n"
        (models / f"{name}__active_consumer.sql").write_text(
            config + "select * from {{ ref('" + name + "__active_view') }}\n",
            encoding="utf-8",
        )
        (models / f"{name}__delta_consumer.sql").write_text(
            config + "{{ mpzf.mpzf_delta_sql('" + name + "') }}\n",
            encoding="utf-8",
        )

    def stage(self, definition, records):
        equal_json(
            self.operation(
                "native_stage",
                {
                    "identifier": STAGE,
                    "columns": definition["columns"],
                    "records": records,
                },
            ),
            [{"rows": len(records)}],
            "stage row count",
        )


def records_for(path):
    return [{"row": index, **record} for index, record in enumerate(rows(path), 1)]


def values(definition, row):
    result = []
    for col in definition["columns"]:
        value = row.get(col["name"])
        if value is not None and col["type"].startswith("decimal("):
            scale = int(col["type"].split(",")[1].removesuffix(")"))
            value = f"{Decimal(value):.{scale}f}"
        result.append(value)
    return result


def load_args(name, request, digest, schema):
    return {
        "name": name,
        "request_id": request,
        "sha256": digest,
        "stage_schema": schema,
        "stage_identifier": STAGE,
    }


def verify_state(dbt, definition, images, pending=(), *, activated_at=None):
    active = {}
    physical_images = []
    model_images = []
    activated_at = activated_at or {}
    for event in images:
        data = event["data"]
        key = tuple(data[field] for field in definition["primary_key"])
        image = event["image"]
        stamp = activated_at[event["seq"]]
        data_values = values(definition, data)
        if image in ("new", "after"):
            active[key] = [stamp, *data_values]
        elif image == "delete":
            del active[key]
        metadata = [event["seq"], event["row"], event["part"], image]
        physical_images.append([*metadata, *data_values])
        model_images.append([*metadata, stamp, *data_values])
    expected = {
        "active": [active[key] for key in sorted(active)],
        "inbound": list(pending),
    }
    for generated in (False, True):
        equal_json(
            dbt.operation("native_read", {**definition, "generated": generated}),
            [{**expected, "images": model_images if generated else physical_images}],
            "generated reporting views" if generated else "managed physical tables",
        )


def inbound_rows(definition, seq, request_id, records, received_at):
    return [
        [
            seq,
            row["row"],
            request_id,
            row["op"],
            received_at,
            *values(definition, row["data"]),
        ]
        for row in records
    ]


def inbound_package(dbt, name, seq, prior_stamps, row_count, earliest):
    (snapshot,) = dbt.operation("native_inbound_stamps", {"name": name, "seq": seq})
    stamps = snapshot["stamps"]
    stamp = stamps[-1]
    equal_json(
        stamps,
        [*prior_stamps, *([stamp] * row_count)],
        "each package shares its own unchanged receive time",
    )
    if stamp is None or not earliest <= stamp <= snapshot["now"]:
        raise AssertionError(
            f"Package receive time {stamp!r} is outside its commit window"
        )
    return stamp


def status(
    dbt,
    args,
    state,
    seq,
    input_rows,
    parts,
    *,
    started=True,
    activated=None,
    blocked=False,
):
    (receipt,) = dbt.operation("mpzf_request_status", args)
    timestamps = {
        key: receipt[key] for key in ("started_at", "loaded_at", "activated_at")
    }
    equal_json(
        receipt,
        {
            "object": args["name"],
            "request_id": args["request_id"],
            "seq": seq,
            "state": state,
            "input_rows": input_rows,
            "parts": parts,
            "ready_to_activate": state == "Loaded" and not blocked,
            **timestamps,
        },
        "request status",
    )
    equal_json(
        {key: value is not None for key, value in timestamps.items()},
        {
            "started_at": started,
            "loaded_at": started and state != "Writing",
            "activated_at": state == "Activated" if activated is None else activated,
        },
        f"{state} timestamp availability",
    )
    recorded = [value for value in timestamps.values() if value is not None]
    for value in recorded:
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z", value):
            raise AssertionError(f"Expected a UTC timestamp, got {value!r}")
    equal_json(recorded, sorted(recorded), "request transition time order")
    return receipt


def load_multipart_first(dbt, definition, schema, load_later):
    name = definition["name"]
    args = {"name": name, "request_id": "r1"}
    fixture = FIXTURES / f"{name}.r1.ndjson"
    records = records_for(fixture)
    raw_lines = fixture.read_bytes().splitlines(keepends=True)
    first = records[:3]
    first_count = len(first)
    second = records[first_count:]
    first_args = {
        **load_args(
            name,
            "r1",
            hashlib.sha256(b"".join(raw_lines[:first_count])).hexdigest(),
            schema,
        ),
        "part": 1,
    }
    empty_args = {
        **load_args(name, "r1", hashlib.sha256(b"").hexdigest(), schema),
        "part": 2,
    }
    second_args = {
        **load_args(
            name,
            "r1",
            hashlib.sha256(b"".join(raw_lines[first_count:])).hexdigest(),
            schema,
        ),
        "part": 3,
    }
    finish = {**args, "expected_parts": 3, "expected_rows": len(records)}
    (begin,) = dbt.operation("mpzf_begin_load", args)
    equal_json(begin, status(dbt, args, "Writing", 1, 0, 0), "begin status")
    equal_json(dbt.operation("mpzf_begin_load", args), [begin], "begin retry")
    dbt.stage(definition, first)
    if dbt.local:
        verify_multipart_numbers(dbt, first_args, finish)
    dbt.operation("mpzf_append_load", second_args, expected_error="part must follow")
    (before_first,) = dbt.operation("native_inbound_stamps", {"name": name, "seq": 1})
    equal_json(before_first["stamps"], [], "no receive time for a rejected package")
    first_receipt = {
        "object": name,
        "request_id": "r1",
        "seq": 1,
        "part": 1,
        "input_rows": first_count,
        "first_row": 1,
    }
    equal_json(
        dbt.operation("mpzf_append_load", first_args),
        [first_receipt],
        "first part receipt",
    )
    first_stamp = inbound_package(dbt, name, 1, [], first_count, before_first["now"])
    partial = inbound_rows(definition, 1, "r1", first, first_stamp)
    verify_state(dbt, definition, [], partial)
    writing = status(dbt, args, "Writing", 1, first_count, 1)
    equal_json(writing["started_at"], begin["started_at"], "begin time after append")
    dbt.operation(
        "mpzf_finish_load", finish, expected_error="request parts or rows differ"
    )
    dbt.operation(
        "mpzf_activate", args, expected_error="request input is still being written"
    )
    _, _, later, later_receipt = load_later(2, blocked=True)
    pending = inbound_rows(definition, 2, "r2", later, later_receipt["loaded_at"])
    later_args = {"name": name, "request_id": "r2"}
    dbt.operation(
        "mpzf_activate",
        later_args,
        expected_error="after earlier pending request r1",
    )
    dbt.operation(
        "mpzf_load",
        load_args(name, "r1", first_args["sha256"], schema),
        expected_error="request was created by mpzf_begin_load",
    )
    dbt.operation(
        "mpzf_begin_load",
        {"name": name, "request_id": "r2"},
        expected_error="request was created by mpzf_load",
    )
    # r2 replaced the stage with different content. Retrying an accepted part
    # uses its receipt, without rereading the relation or appending any rows.
    equal_json(
        dbt.operation("mpzf_append_load", first_args), [first_receipt], "part replay"
    )
    dbt.operation(
        "mpzf_append_load",
        {**first_args, "sha256": "f" * 64},
        expected_error="part content differs",
    )
    verify_state(dbt, definition, [], [*partial, *pending])
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}), [footer(name, 0)], "open delta"
    )

    # The first ADSO already activated an independent r1 with a different digest.
    other = {"name": "order_lines", "request_id": "r1"}
    status(dbt, other, "Activated", 1, 2, 1)
    dbt.stage(definition, [])
    equal_json(
        dbt.operation("mpzf_append_load", empty_args),
        [{**first_receipt, "part": 2, "first_row": None, "input_rows": 0}],
        "empty part receipt",
    )
    after_empty = status(dbt, args, "Writing", 1, first_count, 2)
    local_second = [{**row, "row": index} for index, row in enumerate(second, 1)]
    dbt.stage(definition, [*local_second, local_second[-1]])
    dbt.operation("mpzf_append_load", second_args, expected_error="ordinals")
    equal_json(
        status(dbt, args, "Writing", 1, first_count, 2),
        after_empty,
        "rejected part is atomic",
    )
    dbt.stage(definition, local_second)
    if dbt.local:
        verify_append_rollback(
            dbt, definition, second_args, after_empty, [*partial, *pending]
        )
    equal_json(
        dbt.operation("mpzf_append_load", second_args),
        [
            {
                **first_receipt,
                "part": 3,
                "first_row": first_count + 1,
                "input_rows": len(second),
            }
        ],
        "global row offset after an empty part",
    )
    second_stamp = inbound_package(
        dbt,
        name,
        1,
        [first_stamp] * first_count,
        len(second),
        later_receipt["loaded_at"],
    )
    dbt.operation(
        "mpzf_finish_load",
        {**finish, "expected_rows": len(records) + 1},
        expected_error="request parts or rows differ",
    )
    writing = status(dbt, args, "Writing", 1, len(records), 3)
    if dbt.local:
        dbt.operation("native_finish_fault", {"enabled": True})
        try:
            dbt.operation(
                "mpzf_finish_load",
                finish,
                expected_error=("MPZF_BACKEND", "inbound rows do not match request"),
            )
            equal_json(
                dbt.operation("mpzf_request_status", args),
                [writing],
                "invalid payload leaves multipart request open",
            )
        finally:
            dbt.operation("native_finish_fault", {"enabled": False})
    (loaded,) = dbt.operation("mpzf_finish_load", finish)
    equal_json(
        loaded, status(dbt, args, "Loaded", 1, len(records), 3), "finished status"
    )
    equal_json(loaded["started_at"], writing["started_at"], "begin time after finish")
    if second_stamp > loaded["loaded_at"]:
        raise AssertionError("Package receive time is after multipart finish")
    equal_json(dbt.operation("mpzf_finish_load", finish), [loaded], "finish retry")
    dbt.operation(
        "mpzf_append_load",
        {**second_args, "part": 4},
        expected_error="request input is already complete",
    )
    partial.extend(inbound_rows(definition, 1, "r1", second, second_stamp))
    return [*partial, *pending], loaded, first_args, first_receipt, finish


def verify_cursor_inputs(dbt, definition):
    name = definition["name"]
    for bound in (False, True, -1, 0.5, f"{name}@01", f"{name}@9223372036854775808"):
        dbt.operation(
            "mpzf_delta",
            {"name": name, "through": bound},
            expected_error="invalid cursor",
        )
    equal_json(
        dbt.operation("mpzf_delta", {"name": name, "after": 0, "through": f"{name}@0"}),
        [footer(name, 0)],
        "zero cursor on an empty journal",
    )


def verify_invalid_orders(dbt, definition, schema):
    name = definition["name"]
    args = load_args(name, "r1", "f" * 64, schema)
    first, second = records_for(FIXTURES / "order_lines.r1.ndjson")
    for record in (
        {**second, "row": None},
        {**second, "row": 0},
        {**second, "op": None},
        {**second, "op": "upsert "},
        {**second, "op": "delete"},  # A delete must not supply an amount.
        {**second, "data": {**second["data"], "amount": None}},
    ):
        dbt.stage(definition, [first, record])
        dbt.operation("mpzf_load", args, expected_error="invalid staged record")
    dbt.stage(definition, [first, {**second, "row": 3}])
    dbt.operation("mpzf_load", args, expected_error="ordinals")
    dbt.operation(
        "mpzf_request_status",
        {"name": name, "request_id": "r1"},
        expected_error="unknown request",
    )


def verify_stage_schema(dbt, definition, schema):
    name = definition["name"]
    args = load_args(name, "r1", "f" * 64, schema)
    order_id, line_no, amount = definition["columns"]
    for columns, error in (
        ([order_id, line_no], "missing staged column amount"),
        (
            [order_id, line_no, amount, {"name": "tax", "type": "text"}],
            "unexpected staged column tax",
        ),
        (
            [order_id, line_no, {**amount, "type": "decimal(12,3)"}],
            "amount must have type decimal(12,2)",
        ),
        (
            [order_id, line_no, {**amount, "type": "decimal(13,2)"}],
            "amount must have type decimal(12,2)",
        ),
    ):
        dbt.stage({**definition, "columns": columns}, [])
        dbt.operation("mpzf_load", args, expected_error=error)
    dbt.operation(
        "mpzf_load",
        {**args, "stage_identifier": STAGE.upper()},
        expected_error="missing staged column _mpzf_row",
    )


def verify_storage_guard(dbt, definition, schema):
    name = definition["name"]
    first, second = records_for(FIXTURES / "order_lines.r1.ndjson")
    first["data"]["amount"] = "123.56"
    dbt.stage(definition, [first, second])
    args = load_args(name, "r1", "f" * 64, schema)
    for fault, error in (
        ("inbound", "incompatible physical column order_lines__inbound.amount"),
        ("active", "incompatible physical column order_lines__active.amount"),
        ("change_log", "incompatible physical column order_lines__change_log.amount"),
        ("timestamp", "unexpected physical table shape: order_lines__inbound"),
        ("owner", "unmanaged or missing physical table: order_lines__inbound"),
    ):
        dbt.operation("native_storage_fault", {"fault": fault})
        try:
            dbt.operation("mpzf_load", args, expected_error=error)
            dbt.operation(
                "mpzf_request_status",
                {"name": name, "request_id": "r1"},
                expected_error="unknown request",
            )
        finally:
            dbt.operation("native_storage_fault", {"fault": fault, "restore": True})
        verify_state(dbt, definition, [])


def verify_queued_correction(dbt, definition, args, pending, activated_at):
    # Removing the last correction would otherwise publish 115.00 instead of 125.00.
    receipt = status(dbt, args, "Loaded", 2, 2, 1)
    history = stream(args["name"], 0, 1)
    for fault in (
        "missing",
        "ordinal",
        "id",
        "operation",
        "delete_payload",
        "required",
    ):
        dbt.operation("native_queue_fault", {"fault": fault})
        try:
            before = dbt.operation("native_read", definition)
            dbt.operation(
                "mpzf_activate",
                args,
                expected_error=("MPZF_BACKEND", "inbound rows do not match request"),
            )
            equal_json(dbt.operation("native_read", definition), before, fault)
            equal_json(dbt.operation("mpzf_request_status", args), [receipt], fault)
            equal_json(
                dbt.operation("mpzf_delta", {"name": args["name"]}), history, fault
            )
        finally:
            dbt.operation("native_queue_fault", {"fault": fault, "restore": True})
    verify_state(dbt, definition, history[:-1], pending, activated_at=activated_at)


def verify_load_replay(dbt, args, receipt):
    # The producer can retire its stage as soon as the load commits.
    dbt.operation("native_drop_stage", {"identifier": STAGE})
    retry = {
        "name": args["name"],
        "request_id": args["request_id"],
        "sha256": args["sha256"].upper(),
    }
    equal_json(
        dbt.operation("mpzf_load", retry), [receipt], "digest case and missing stage"
    )
    for digest in ("a" * 63, "0" * 63 + "g", "f" * 64 + " "):
        dbt.operation(
            "mpzf_load",
            {**retry, "sha256": digest},
            expected_error="exactly 64 hexadecimal digits",
        )
    dbt.operation(
        "mpzf_load",
        {**retry, "sha256": "0" * 64},
        expected_error="request content differs",
    )


def verify_multipart_numbers(dbt, first_args, finish):
    for part in (0, True, 1.5, "1", 2**63):
        dbt.operation(
            "mpzf_append_load",
            {**first_args, "part": part},
            expected_error="invalid part",
        )
    for field in ("expected_parts", "expected_rows"):
        for bad in (-1, False, "0"):
            dbt.operation(
                "mpzf_finish_load",
                {**finish, field: bad},
                expected_error=f"invalid {field}",
            )


def verify_append_rollback(dbt, definition, append, writing, pending):
    args = {"name": append["name"], "request_id": append["request_id"]}
    ledger = dbt.operation("native_request_parts", args)
    dbt.operation("native_append_fault", {"enabled": True})
    try:
        dbt.operation(
            "mpzf_append_load",
            append,
            expected_error=("Duplicate key", "violates unique constraint"),
        )
        equal_json(
            dbt.operation("native_request_parts", args),
            ledger,
            "append rollback preserves parts",
        )
        equal_json(
            dbt.operation("mpzf_request_status", args),
            [writing],
            "append rollback preserves totals",
        )
        verify_state(dbt, definition, [], pending)
    finally:
        dbt.operation("native_append_fault", {"enabled": False})


def verify_empty_cancellations(dbt, name, checkpoint):
    # Distinct request IDs differ only by a trailing space.
    first = {"name": name, "request_id": "vendor's return"}
    second = {**first, "request_id": first["request_id"] + " "}
    dbt.operation("mpzf_begin_load", first)
    dbt.operation("mpzf_begin_load", second)
    writing = status(dbt, first, "Writing", checkpoint + 1, 0, 0)
    dbt.operation("native_storage_fault", {"fault": "owner"})
    try:
        dbt.operation(
            "mpzf_cancel_load",
            {**first, "reason": "withdrawn "},
            expected_error="unmanaged or missing physical table",
        )
        equal_json(
            dbt.operation("mpzf_request_status", first), [writing], "lost ownership"
        )
    finally:
        dbt.operation("native_storage_fault", {"fault": "owner", "restore": True})
    for args, seq in ((second, checkpoint + 2), (first, checkpoint + 1)):
        cancel = {**args, "reason": "withdrawn "}
        (receipt,) = dbt.operation("mpzf_cancel_load", cancel)
        equal_json(
            [
                receipt[k]
                for k in ("seq", "state", "parts", "input_rows", "cancel_reason")
            ],
            [seq, "Cancelled", 0, 0, cancel["reason"]],
            "cancel before first part",
        )
        dbt.operation(
            "mpzf_cancel_load",
            {**args, "reason": "withdrawn"},
            expected_error="cancellation reason differs",
        )
        equal_json(
            dbt.operation("mpzf_cancel_load", cancel), [receipt], "exact reason retry"
        )
        if args == second:
            equal_json(
                dbt.operation("mpzf_request_status", first),
                [writing],
                "earlier request unchanged",
            )
    equal_json(
        dbt.operation("mpzf_delta", {"name": name, "after": checkpoint}),
        [footer(name, checkpoint)],
        "consecutive cancellations preserve the checkpoint",
    )


def verify_sequence_limit(dbt, schema):
    name = "order_lines"
    maximum = 2**63 - 1
    definition = manifest(name)
    dbt.operation("native_last_sequence")
    dbt.stage(definition, [])
    args = load_args(name, "last", hashlib.sha256(b"").hexdigest(), schema)
    (loaded,) = dbt.operation("mpzf_load", args)
    equal_json(loaded["seq"], maximum, "last available request")
    last = {"name": name, "request_id": "last"}
    (activated,) = dbt.operation("mpzf_activate", last)
    equal_json(activated["cursor"], f"{name}@{maximum}", "last activation")
    for operation, request in (("mpzf_load", args), ("mpzf_begin_load", last)):
        dbt.operation(
            operation,
            {**request, "request_id": "overflow"},
            expected_error="request sequence exhausted",
        )
    equal_json(dbt.operation("mpzf_load", args), [loaded], "retry after exhaustion")
    equal_json(
        dbt.operation("mpzf_activate", last), [activated], "activation replay at limit"
    )
    equal_json(
        dbt.operation("mpzf_delta", {"name": name, "after": f"{name}@{maximum}"}),
        [footer(name, maximum)],
        "last CLI checkpoint",
    )
    equal_json(
        dbt.operation(
            "native_read_export",
            {
                "name": name,
                "columns": definition["columns"],
                "after_seq": maximum - 1,
                "through_seq": f"{name}@{maximum}",
            },
        ),
        [export_rows(definition, [], {}, maximum)],
        "last fixed SQL checkpoint",
    )


def run_object(dbt, warehouse, name):
    schema = warehouse["schema"]
    definition = manifest(name)
    golden = rows(EXPECTED / f"{name}.delta.ndjson")
    final = int(golden[-1]["cursor"].rsplit("@", 1)[1])
    generated = dbt.generate(name)
    equal_json(dbt.generate(name), generated, "idempotent name-only generation")
    for _ in range(2):
        equal_json(
            dbt.operation("mpzf_create_registered", {"name": name}),
            [{"object": name}],
            "name-only provision receipt",
        )
    dbt.add_consumers(name)
    dbt.build(name)
    dbt.verify_dependencies(name)
    verify_timestamp_schema(dbt, name)
    if warehouse["adapter"] == "duckdb" and name == "order_lines":
        equal_json(
            dbt.operation("native_primary_key"),
            [definition["primary_key"]],
            "physical key order",
        )
    incompatible = {**definition, "columns": definition["columns"][::-1]}
    dbt.operation("mpzf_create", incompatible, expected_error="incompatible definition")
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}),
        [footer(name, 0)],
        "initial checkpoint",
    )

    if dbt.local and name == "order_lines":
        verify_cursor_inputs(dbt, definition)
        verify_stage_schema(dbt, definition, schema)
        verify_invalid_orders(dbt, definition, schema)
        verify_storage_guard(dbt, definition, schema)

    first = records_for(FIXTURES / f"{name}.r1.ndjson")
    bad_args = load_args(name, "r1", "f" * 64, schema)
    dbt.stage(definition, [*first, first[-1]])
    dbt.operation("mpzf_load", bad_args, expected_error="ordinals")
    bad_row = {
        **first[-1],
        "data": {**first[-1]["data"], definition["primary_key"][0]: None},
    }
    dbt.stage(definition, [*first[:-1], bad_row])
    dbt.operation("mpzf_load", bad_args, expected_error="invalid staged record")
    verify_state(dbt, definition, [])

    def load(seq, *, blocked=False):
        request = f"r{seq}"
        path = FIXTURES / f"{name}.{request}.ndjson"
        records = records_for(path)
        # The supplied ordinals and column names must determine the result.
        dbt.stage({**definition, "columns": definition["columns"][::-1]}, records[::-1])
        args = load_args(
            name, request, hashlib.sha256(path.read_bytes()).hexdigest(), schema
        )
        receipt = {
            "object": name,
            "request_id": request,
            "seq": seq,
            "input_rows": len(records),
        }
        equal_json(dbt.operation("mpzf_load", args), [receipt], "load receipt")
        loaded = status(
            dbt,
            {"name": name, "request_id": request},
            "Loaded",
            seq,
            len(records),
            1,
            blocked=blocked,
        )
        return args, receipt, records, loaded

    multipart = name == "line_notes"
    if multipart:
        pending, loaded, first_args, first_receipt, finish = load_multipart_first(
            dbt, definition, schema, load
        )
    else:
        first_args, first_receipt, first, first_loaded = load(1)
        equal_json(
            dbt.operation("mpzf_load", first_args), [first_receipt], "load retry"
        )
        if dbt.local:
            verify_load_replay(dbt, first_args, first_receipt)
        _, _, second, second_loaded = load(2, blocked=True)
        pending = [
            *inbound_rows(definition, 1, "r1", first, first_loaded["loaded_at"]),
            *inbound_rows(definition, 2, "r2", second, second_loaded["loaded_at"]),
        ]
    dbt.operation(
        "mpzf_activate", {"name": name, "request_id": "r2"}, expected_error="r1"
    )
    verify_state(dbt, definition, [], pending)
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}),
        [footer(name, 0)],
        "unactivated delta",
    )

    if warehouse["adapter"] == "duckdb" and name == "order_lines":
        verify_alias_guard(dbt, definition, pending)

    activated_at = {}
    for seq in range(1, final + 1):
        request = f"r{seq}"
        args = {"name": name, "request_id": request}
        if seq > 2:
            _, _, records, loaded = load(seq)
            pending = inbound_rows(
                definition, seq, request, records, loaded["loaded_at"]
            )
            verify_state(
                dbt,
                definition,
                stream(name, 0, seq - 1)[:-1],
                pending,
                activated_at=activated_at,
            )
        request_rows = sum(row[0] == seq for row in pending)
        request_parts = 3 if multipart and seq == 1 else 1
        wanted = stream(name, seq - 1, seq)
        kinds = [image["image"] for image in wanted[:-1]]
        receipt = {
            "object": name,
            "request_id": request,
            "seq": seq,
            "inserted_keys": kinds.count("new"),
            "updated_keys": kinds.count("after"),
            "deleted_keys": kinds.count("delete"),
            "image_count": len(kinds),
            "cursor": f"{name}@{seq}",
        }
        if seq == 2 and warehouse["adapter"] == "duckdb" and name == "order_lines":
            if dbt.local:
                verify_queued_correction(dbt, definition, args, pending, activated_at)
            verify_activation_rollback(dbt, definition, args, pending, activated_at)
        equal_json(
            dbt.operation("mpzf_activate", args), [receipt], "activation receipt"
        )
        committed = status(dbt, args, "Activated", seq, request_rows, request_parts)
        activated_at[seq] = committed["activated_at"]
        equal_json(dbt.operation("mpzf_activate", args), [receipt], "activation retry")
        equal_json(
            dbt.operation("mpzf_request_status", args),
            [committed],
            "activation retry preserves the recorded time",
        )
        bounded = {
            "name": name,
            "after": f"{name}@{seq - 1}",
            "through": f"{name}@{seq}",
        }
        equal_json(dbt.operation("mpzf_delta", bounded), wanted, "bounded delta")
        pending = [row for row in pending if row[0] != seq]
        if seq == 1:
            dbt.build(name, full_refresh=True)
        verify_state(
            dbt,
            definition,
            stream(name, 0, seq)[:-1],
            pending,
            activated_at=activated_at,
        )

    if multipart:
        activated = status(
            dbt,
            {"name": name, "request_id": "r1"},
            "Activated",
            1,
            finish["expected_rows"],
            finish["expected_parts"],
        )
        for key in ("started_at", "loaded_at"):
            equal_json(activated[key], loaded[key], f"{key} after activation")
        equal_json(
            dbt.operation("mpzf_finish_load", finish), [activated], "late finish retry"
        )
        equal_json(
            dbt.operation("mpzf_append_load", first_args),
            [first_receipt],
            "late part retry",
        )
    else:
        equal_json(
            dbt.operation("mpzf_load", first_args),
            [first_receipt],
            "load retry after activation",
        )
        dbt.operation("mpzf_load", bad_args, expected_error="request content differs")
    dbt.operation(
        "mpzf_delta",
        {"name": name, "through": f"{name}@{final + 1}"},
        expected_error="cursor",
    )
    for _ in range(2):
        dbt.build(name)
        verify_state(dbt, definition, golden[:-1], activated_at=activated_at)
        equal_json(
            dbt.operation("mpzf_delta", {"name": name}), golden, "history after rebuild"
        )
    verify_empty_request(dbt, definition, schema, final, golden, activated_at)
    if multipart:
        verify_empty_multipart(dbt, name, final + 2)
    print(
        f"{name}: {final} fixture requests, {len(golden) - 1} ordered images, empty request verified",
        flush=True,
    )

    final_checkpoint = final + (2 if multipart else 1)
    return definition, [*golden[:-1], footer(name, final_checkpoint)], activated_at


def verify_alias_guard(dbt, definition, pending):
    name = definition["name"]
    path = dbt.project / "models" / "adsos" / name / f"{name}__active_view.sql"
    original = path.read_text(encoding="utf-8")
    alias = f"alias='{name}__active_view'"
    if alias not in original:
        raise AssertionError("generated active model is missing its expected alias")
    path.write_text(
        original.replace(alias, "alias='line_notes__active'"), encoding="utf-8"
    )
    try:
        dbt.build(
            name,
            full_refresh=True,
            expected_error="resolves to a reserved physical relation name",
        )
    finally:
        path.write_text(original, encoding="utf-8")
    dbt.build(name)
    verify_state(dbt, definition, [], pending)


def verify_build_guard(dbt, adapter):
    project = dbt.project / "dbt_project.yml"
    original = project.read_text(encoding="utf-8")
    config = json.loads(original)
    config["on-run-start"] = ["{{ mpzf.mpzf_check_destinations() }}"]
    project.write_text(json.dumps(config), encoding="utf-8")
    model = dbt.project / "models" / "native_destination_probe.sql"
    selection = ("build", "--select", model.stem, "--full-refresh")
    alias = "alias='LINE_NOTES__ACTIVE', materialized='table'"
    try:
        model.write_text(
            "{{ config(" + alias + ") }}\nselect 1 as probe\n", encoding="utf-8"
        )
        dbt.run(
            *selection,
            expected_error=(
                "MPZF_INPUT ",
                "reserved physical relation name",
                "native_destination_probe",
                "LINE_NOTES__ACTIVE",
            ),
        )
        if adapter == "duckdb":
            model.write_text(
                "{{ config("
                + alias
                + ", schema='native_acceptance') }}\nselect 1 as probe\n",
                encoding="utf-8",
            )
            dbt.operation("mpzf.mpzf_check_destinations")
            dbt.run(*selection)
            if dbt.local:
                verify_unselected_destination_collisions(dbt, selection)
    finally:
        model.unlink(missing_ok=True)
        project.write_text(original, encoding="utf-8")


def verify_unselected_destination_collisions(dbt, selection):
    cases = (
        ("seed", "LINE_NOTES__CHANGE_LOG", {}),
        (
            "snapshot",
            "_MPZF_REQUESTS",
            {"strategy": "check", "unique_key": "probe", "check_cols": "all"},
        ),
    )
    for kind, alias, config in cases:
        folder = dbt.project / f"{kind}s"
        folder.mkdir(exist_ok=True)
        node = f"native_destination_{kind}"
        resource = {"name": node, "config": {"alias": alias, **config}}
        files = {}
        if kind == "seed":
            files[folder / f"{node}.csv"] = "id\n1\n"
        else:
            resource["relation"] = "ref('native_destination_probe')"
        files[folder / f"{node}.yml"] = json.dumps(
            {"version": 2, f"{kind}s": [resource]}
        )
        try:
            for path, content in files.items():
                path.write_text(content, encoding="utf-8")
            dbt.run(
                *selection,
                expected_error=(
                    "MPZF_INPUT ",
                    "reserved physical relation name",
                    node,
                    alias,
                ),
            )
        finally:
            for path in files:
                path.unlink(missing_ok=True)


def verify_exact_schema_guard(dbt, definition):
    diagnostic = (
        "MPZF_BACKEND ",
        '."MAIN"',
        "must be an existing schema with exact catalog spelling",
    )
    local_profile(dbt.project, schema="MAIN")
    try:
        dbt.operation(
            "mpzf_create_registered",
            {"name": definition["name"]},
            expected_error=diagnostic,
        )
        dbt.operation(
            "native_read_export",
            {"name": definition["name"], "columns": definition["columns"]},
            expected_error=diagnostic,
        )
    finally:
        local_profile(dbt.project)


def export_rows(definition, images, activation_times, checkpoint):
    cursor = f"{definition['name']}@{checkpoint}"
    final_row = ["checkpoint", cursor, *([None] * (5 + len(definition["columns"])))]
    return [
        [
            "change",
            None,
            image["seq"],
            image["row"],
            image["part"],
            image["image"],
            activation_times[image["seq"]],
            *values(definition, image["data"]),
        ]
        for image in images
    ] + [final_row]


def verify_lifecycle_features(dbt, warehouse, final_state):
    definition, history, activation_times = final_state
    name = definition["name"]
    previous = int(history[-1]["cursor"].rsplit("@", 1)[1])
    cancelled_seq, corrected_seq = previous + 1, previous + 2
    images = history[:-1]
    active = rows(EXPECTED / f"{name}.active.ndjson")
    before = next(
        row for row in active if row["order_id"] == "A" and row["line_no"] == 1
    )
    removed = next(row for row in active if row["order_id"] == "é")
    revised = {**before, "note": "approved correction"}

    def stage_request(request, records):
        dbt.stage(definition, records)
        digest = hashlib.sha256(json.dumps(records).encode()).hexdigest()
        return load_args(name, request, digest, warehouse["schema"])

    cancellation = {
        "name": name,
        "request_id": r"\x00" if dbt.local else "withdrawn-delivery",
    }
    if dbt.local:
        dbt.operation(
            "mpzf_begin_load",
            {**cancellation, "request_id": "withdrawn\x00delivery"},
            expected_error="request_id must be a nonempty string without NUL",
        )
    dbt.operation("mpzf_begin_load", cancellation)
    provisional = [
        {"row": 1, "op": "upsert", "data": {**before, "note": "unconfirmed"}}
    ]
    append = {**stage_request(cancellation["request_id"], provisional), "part": 1}
    dbt.operation("mpzf_append_load", append)
    (received,) = dbt.operation(
        "native_inbound_stamps", {"name": name, "seq": cancelled_seq}
    )
    pending = inbound_rows(
        definition,
        cancelled_seq,
        cancellation["request_id"],
        provisional,
        received["stamps"][0],
    )
    empty_part = {**stage_request(cancellation["request_id"], []), "part": 2}
    dbt.operation("mpzf_append_load", empty_part)
    writing = status(dbt, cancellation, "Writing", cancelled_seq, 1, 2)
    part_ledger = dbt.operation("native_request_parts", cancellation)
    equal_json(
        part_ledger,
        [[[1, append["sha256"], 1, 1], [2, empty_part["sha256"], 0, None]]],
        "accepted part digests",
    )

    correction = {"name": name, "request_id": "approved-delivery"}
    records = [
        {"row": 1, "op": "upsert", "data": revised},
        {
            "row": 2,
            "op": "delete",
            "data": {key: removed[key] for key in definition["primary_key"]},
        },
    ]
    dbt.operation("mpzf_load", stage_request(correction["request_id"], records))
    blocked = status(dbt, correction, "Loaded", corrected_seq, 2, 1, blocked=True)
    remaining = inbound_rows(
        definition,
        corrected_seq,
        correction["request_id"],
        records,
        blocked["loaded_at"],
    )
    dbt.operation(
        "mpzf_activate", correction, expected_error="after earlier pending request"
    )
    verify_build_guard(dbt, warehouse["adapter"])
    if dbt.local:
        verify_exact_schema_guard(dbt, definition)
    verify_state(
        dbt, definition, images, [*pending, *remaining], activated_at=activation_times
    )
    equal_json(
        dbt.operation("mpzf_request_status", cancellation),
        [writing],
        "guard preserves writing receipt",
    )
    equal_json(
        dbt.operation("mpzf_request_status", correction),
        [blocked],
        "guard preserves loaded receipt",
    )
    cancel_args = {**cancellation, "reason": "supplier's café feed withdrawn"}
    if dbt.local:
        cancel_args["reason"] += r"\x00"
        dbt.operation(
            "mpzf_cancel_load",
            {**cancel_args, "reason": "withdrawn\x00delivery"},
            expected_error="reason must be a nonblank string without NUL",
        )
    if warehouse["adapter"] == "duckdb":
        dbt.operation("native_cancel_fault", {"enabled": True})
        try:
            dbt.operation(
                "mpzf_cancel_load",
                cancel_args,
                expected_error=("Duplicate key", "violates unique constraint"),
            )
            verify_state(
                dbt,
                definition,
                images,
                [*pending, *remaining],
                activated_at=activation_times,
            )
            equal_json(
                dbt.operation("mpzf_request_status", cancellation),
                [writing],
                "cancellation rollback preserves receipt",
            )
            equal_json(
                dbt.operation("native_request_parts", cancellation),
                part_ledger,
                "cancellation rollback preserves part ledger",
            )
        finally:
            dbt.operation("native_cancel_fault", {"enabled": False})

    dbt.operation(
        "mpzf_cancel_load",
        {**cancel_args, "reason": " \t"},
        expected_error="reason must be a nonblank string without NUL",
    )
    dbt.operation(
        "mpzf_cancel_load",
        {**correction, "reason": "too late"},
        expected_error="only a Writing multipart request can be cancelled",
    )
    (cancelled,) = dbt.operation("mpzf_cancel_load", cancel_args)
    cancelled_at = cancelled["cancelled_at"]
    if not cancelled_at.endswith("Z") or cancelled_at < writing["started_at"]:
        raise AssertionError(f"Invalid UTC cancellation time {cancelled_at!r}")
    equal_json(
        cancelled,
        {
            **writing,
            "state": "Cancelled",
            "cancelled_at": cancelled_at,
            "cancel_reason": cancel_args["reason"],
        },
        "cancelled status and audit",
    )
    equal_json(
        dbt.operation("mpzf_cancel_load", cancel_args),
        [cancelled],
        "cancellation replay",
    )
    dbt.operation(
        "mpzf_cancel_load",
        {**cancel_args, "reason": "different reason"},
        expected_error="cancellation reason differs",
    )
    for operation, args in (
        ("mpzf_begin_load", cancellation),
        ("mpzf_append_load", append),
        ("mpzf_finish_load", {**cancellation, "expected_parts": 2, "expected_rows": 1}),
        ("mpzf_activate", cancellation),
        ("mpzf_load", {key: value for key, value in append.items() if key != "part"}),
    ):
        dbt.operation(operation, args, expected_error="request is cancelled")
    equal_json(
        dbt.operation("mpzf_request_status", cancellation),
        [cancelled],
        "cancelled receipt remains terminal",
    )
    equal_json(
        dbt.operation("native_request_parts", cancellation),
        part_ledger,
        "cancellation retains accepted parts",
    )
    verify_state(dbt, definition, images, remaining, activated_at=activation_times)
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}),
        history,
        "cancellation leaves checkpoint and history unchanged",
    )
    status(dbt, correction, "Loaded", corrected_seq, 2, 1)

    changes = [
        {
            "type": "change",
            "object": name,
            "seq": corrected_seq,
            "row": row,
            "part": part,
            "image": kind,
            "data": data,
        }
        for row, part, kind, data in [
            (1, 0, "before", before),
            (1, 1, "after", revised),
            (2, 0, "delete", removed),
        ]
    ]
    verify_bounded_export(
        dbt, definition, images, activation_times, previous, correction, changes
    )


def verify_bounded_export(
    dbt, definition, images, activation_times, previous, correction, changes
):
    name = definition["name"]
    corrected_seq = changes[0]["seq"]
    export = dbt.project / "models" / f"{name}__export_consumer.sql"
    export.write_text(
        "{{ config(materialized='view') }}\n"
        + "{{ mpzf.mpzf_export_delta_sql('"
        + name
        + "', after_seq=1) }}\n",
        encoding="utf-8",
    )
    dbt.run("build", "--select", export.stem)

    def read_export(expected, **bounds):
        args = {"name": name, "columns": definition["columns"], **bounds}
        equal_json(
            dbt.operation("native_read_export", args),
            [expected],
            "bounded export rows and checkpoint",
        )

    initial = export_rows(
        definition,
        [image for image in images if image["seq"] > 1],
        activation_times,
        previous,
    )
    read_export(initial, frozen=True)
    (schema,) = dbt.operation("native_schema_columns")
    export_types = {
        column: kind
        for table, column, kind, _ in schema
        if table.lower() == export.stem
    }
    change_types = {
        column: kind
        for table, column, kind, _ in schema
        if table.lower() == f"{name}__change_log_view"
    }
    expected_columns = {
        "_mpzf_seq",
        "_mpzf_row",
        "_mpzf_part",
        "_mpzf_image",
        "_mpzf_activated_at",
        *(column["name"] for column in definition["columns"]),
    }
    export_metadata = {"_mpzf_record_type", "_mpzf_cursor"}
    equal_json(sorted(change_types), sorted(expected_columns), "change-log columns")
    equal_json(
        sorted(export_types),
        sorted(expected_columns | export_metadata),
        "export columns",
    )
    equal_json(
        {column: export_types[column] for column in change_types},
        change_types,
        "export preserves change types",
    )
    for column in export_metadata:
        if export_types[column].upper() not in ("VARCHAR", "TEXT"):
            raise AssertionError(
                f"Unexpected export type for {column}: {export_types[column]}"
            )

    dbt.operation(
        "native_read_export",
        {
            "name": name,
            "columns": definition["columns"],
            "through_seq": corrected_seq - 1,
        },
        expected_error="cursor exceeds the committed checkpoint",
    )
    equal_json(
        dbt.operation("mpzf_activate", correction),
        [
            {
                "request_id": correction["request_id"],
                "object": name,
                "seq": corrected_seq,
                "inserted_keys": 0,
                "updated_keys": 1,
                "deleted_keys": 1,
                "image_count": 3,
                "cursor": f"{name}@{corrected_seq}",
            }
        ],
        "activation crosses the cancelled sequence",
    )
    applied = status(dbt, correction, "Activated", corrected_seq, 2, 1)
    activation_times = {**activation_times, corrected_seq: applied["activated_at"]}
    verify_state(dbt, definition, [*images, *changes], activated_at=activation_times)
    read_export(initial, frozen=True)
    read_export(initial, after_seq=1, through_seq=previous)
    # Once the correction commits, the cancelled sequence is inside the
    # published range. Splitting there must neither lose nor repeat a change.
    cancelled_seq = corrected_seq - 1
    read_export(
        export_rows(definition, [], activation_times, cancelled_seq),
        after_seq=previous,
        through_seq=cancelled_seq,
    )
    read_export(
        export_rows(definition, changes, activation_times, corrected_seq),
        after_seq=cancelled_seq,
        through_seq=corrected_seq,
    )
    read_export(
        export_rows(definition, changes, activation_times, corrected_seq),
        after_seq=previous,
    )
    read_export(
        export_rows(definition, [], activation_times, corrected_seq),
        after_seq=corrected_seq,
    )
    equal_json(
        dbt.operation("mpzf_delta", {"name": name, "after": f"{name}@{previous}"}),
        [*changes, footer(name, corrected_seq)],
        "live CLI sees the newer activation",
    )
    for bounds in (
        {"after_seq": corrected_seq + 1},
        {"through_seq": corrected_seq + 1},
        {"after_seq": corrected_seq, "through_seq": previous},
        {"after_seq": "order_lines@0"},
        {"after_seq": True},
    ):
        dbt.operation(
            "native_read_export",
            {"name": name, "columns": definition["columns"], **bounds},
            expected_error="cursor",
        )
    empty = {"name": name, "request_id": "empty-export-delivery"}
    dbt.operation("mpzf_begin_load", empty)
    dbt.operation(
        "mpzf_finish_load", {**empty, "expected_parts": 0, "expected_rows": 0}
    )
    dbt.operation("mpzf_activate", empty)
    read_export(
        export_rows(definition, [], activation_times, corrected_seq + 1),
        after_seq=corrected_seq,
    )


def verify_activation_rollback(dbt, definition, args, pending, activated_at):
    # The unique index accepts the current rows and rejects the correction's
    # replacement row after activation writes its before/after images.
    equal_json(
        dbt.operation("native_activation_fault", {"enabled": True}),
        [{"fault_enabled": True}],
        "install activation fault",
    )
    try:
        dbt.operation(
            "mpzf_activate",
            args,
            expected_error=("Duplicate key", "violates unique constraint"),
        )
        verify_state(
            dbt,
            definition,
            stream(args["name"], 0, 1)[:-1],
            pending,
            activated_at=activated_at,
        )
        status(dbt, args, "Loaded", 2, len(pending), 1)
        equal_json(
            dbt.operation("mpzf_delta", {"name": args["name"]}),
            stream(args["name"], 0, 1),
            "checkpoint after activation rollback",
        )
    finally:
        dbt.operation("native_activation_fault", {"enabled": False})


def verify_empty_request(dbt, definition, schema, final, golden, activated_at):
    name = definition["name"]
    seq = final + 1
    request = "empty"
    dbt.stage(definition, [])
    args = load_args(name, request, hashlib.sha256(b"").hexdigest(), schema)
    equal_json(
        dbt.operation("mpzf_load", args),
        [{"object": name, "request_id": request, "seq": seq, "input_rows": 0}],
        "empty load receipt",
    )
    equal_json(
        dbt.operation("mpzf_activate", {"name": name, "request_id": request}),
        [
            {
                "object": name,
                "request_id": request,
                "seq": seq,
                "inserted_keys": 0,
                "updated_keys": 0,
                "deleted_keys": 0,
                "image_count": 0,
                "cursor": f"{name}@{seq}",
            }
        ],
        "empty activation receipt",
    )
    equal_json(
        dbt.operation("mpzf_delta", {"name": name, "after": f"{name}@{final}"}),
        [footer(name, seq)],
        "empty request checkpoint",
    )
    verify_state(dbt, definition, golden[:-1], activated_at=activated_at)


def verify_empty_multipart(dbt, name, seq):
    args = {"name": name, "request_id": "empty-multipart"}
    dbt.operation("mpzf_begin_load", args)
    dbt.operation("mpzf_finish_load", {**args, "expected_parts": 0, "expected_rows": 0})
    status(dbt, args, "Loaded", seq, 0, 0)
    equal_json(
        dbt.operation("mpzf_activate", args),
        [
            {
                "object": name,
                "request_id": args["request_id"],
                "seq": seq,
                "inserted_keys": 0,
                "updated_keys": 0,
                "deleted_keys": 0,
                "image_count": 0,
                "cursor": f"{name}@{seq}",
            }
        ],
        "empty multipart activation receipt",
    )
    equal_json(
        dbt.operation("mpzf_delta", {"name": name, "after": f"{name}@{seq - 1}"}),
        [footer(name, seq)],
        "empty multipart checkpoint",
    )


def verify_timestamp_schema(dbt, name):
    (columns,) = dbt.operation("native_schema_columns")
    tables = {
        "active": "_mpzf_last_changed_at",
        "inbound": "_mpzf_received_at",
        "change_log": "_mpzf_activated_at",
    }
    for kind, field in tables.items():
        table = f"{name}__{kind}"
        view = f"{table}_view"
        # Snowflake folds the default unquoted dbt view name to uppercase.
        # Managed table names and projected timestamp column names are quoted.
        found = sorted(
            (relation.lower() if relation.lower() == view else relation, data_type)
            for relation, column, data_type, _ in columns
            if (relation == table or relation.lower() == view) and column == field
        )
        expected = [view] if kind == "change_log" else [table, view]
        equal_json([relation for relation, _ in found], expected, f"{field} locations")
        for relation, data_type in found:
            if data_type.upper() not in ("TIMESTAMP WITH TIME ZONE", "TIMESTAMP_TZ"):
                raise AssertionError(
                    f"{relation}.{field} has unexpected type {data_type}"
                )


def verify_v1_upgrade(dbt, warehouse):
    name = "order_lines"
    definition = manifest(name)
    fixture_paths = [FIXTURES / f"{name}.r{seq}.ndjson" for seq in (1, 2)]
    digests = [hashlib.sha256(path.read_bytes()).hexdigest() for path in fixture_paths]
    dbt.operation("native_seed_v1", {"digest1": digests[0], "digest2": digests[1]})
    (original_schema,) = dbt.operation("native_schema_columns")
    if not any(table == "_mpzf_requests" for table, *_ in original_schema):
        raise AssertionError(
            "Expected the seeded v1 request table in the column catalog"
        )
    for seq, state in ((1, "Activated"), (2, "Loaded")):
        args = {"name": name, "request_id": f"r{seq}"}
        status(dbt, args, state, seq, 2, 1, started=False, activated=False)
    history = stream(name, 0, 1)
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}),
        history,
        "read-only JSON delta on the original v1 tables",
    )
    equal_json(
        dbt.operation("native_v1_sql_delta"),
        [
            {
                "images": [
                    [
                        event["seq"],
                        event["row"],
                        event["part"],
                        event["image"],
                        *values(definition, event["data"]),
                        None,
                    ]
                    for event in history[:-1]
                ],
                "column": "_mpzf_activated_at",
                "type": "TIMESTAMP WITH TIME ZONE",
                "epoch": 0,
            }
        ],
        "read-only SQL delta on the original v1 tables",
    )
    equal_json(
        dbt.operation("native_schema_columns"),
        [original_schema],
        "request status leaves the v1 schema unchanged",
    )
    for _ in range(2):
        equal_json(
            dbt.operation("mpzf_create_registered", {"name": name}),
            [{"object": name}],
            "idempotent v1 provisioning upgrade",
        )
    dbt.generate(name)
    dbt.add_consumers(name)
    dbt.build(name)
    activated_at = {1: None}
    verify_state(
        dbt,
        definition,
        stream(name, 0, 1)[:-1],
        inbound_rows(definition, 2, "r2", records_for(fixture_paths[1]), None),
        activated_at=activated_at,
    )
    for seq, digest in enumerate(digests, 1):
        request = f"r{seq}"
        equal_json(
            dbt.operation(
                "mpzf_load", load_args(name, request, digest, warehouse["schema"])
            ),
            [{"object": name, "request_id": request, "seq": seq, "input_rows": 2}],
            "migrated one-shot receipt without a staged relation",
        )
        args = {"name": name, "request_id": request}
        state = "Activated" if seq == 1 else "Loaded"
        status(dbt, args, state, seq, 2, 1, started=False, activated=False)
        equal_json(
            dbt.operation("mpzf_activate", args),
            [
                {
                    "object": name,
                    "request_id": request,
                    "seq": seq,
                    "inserted_keys": 2 if seq == 1 else 0,
                    "updated_keys": 0 if seq == 1 else 1,
                    "deleted_keys": 0,
                    "image_count": 2,
                    "cursor": f"{name}@{seq}",
                }
            ],
            "migrated activation receipt",
        )
        activated_at[seq] = status(
            dbt, args, "Activated", seq, 2, 1, started=False, activated=seq == 2
        )["activated_at"]
    expected = stream(name, 0, 2)
    equal_json(dbt.operation("mpzf_delta", {"name": name}), expected, "migrated delta")
    verify_state(dbt, definition, expected[:-1], activated_at=activated_at)
    print("DuckDB v1 migration preserved pending and activated requests", flush=True)


def verify_v02_upgrade(dbt):
    name = "order_lines"
    definition = manifest(name)
    paths = [FIXTURES / f"{name}.r{seq}.ndjson" for seq in range(1, 5)]
    digests = [hashlib.sha256(path.read_bytes()).hexdigest() for path in paths]
    recorded = {
        "initial": "2024-01-02T03:04:05.123456Z",
        "initial_activation": "2024-01-03T03:04:05.123456Z",
        "queued": "2024-01-06T03:04:05.123456Z",
        "multipart_finish": "2024-01-07T03:04:05.123456Z",
    }
    open_path = FIXTURES / f"{name}.r5.ndjson"
    open_digest = hashlib.sha256(
        b"".join(open_path.read_bytes().splitlines(keepends=True)[:4])
    ).hexdigest()
    dbt.operation(
        "native_seed_v02",
        {
            "digests": [*digests, hashlib.sha256(b"").hexdigest()],
            "recorded": recorded,
            "open_part_digest": open_digest,
        },
    )
    (original_schema,) = dbt.operation("native_schema_columns")
    old_history = stream(name, 0, 2)
    first = {"name": name, "request_id": "r1"}
    unknown = {"name": name, "request_id": "r2"}
    queued = {"name": name, "request_id": "r3"}
    multipart = {"name": name, "request_id": "r4"}
    equal_json(
        status(dbt, first, "Activated", 1, 2, 1)["activated_at"],
        recorded["initial_activation"],
        "legacy activation receipt",
    )
    status(dbt, unknown, "Activated", 2, 2, 1, started=False, activated=False)
    equal_json(
        status(dbt, queued, "Loaded", 3, 2, 1)["loaded_at"],
        recorded["queued"],
        "legacy one-step receipt",
    )
    equal_json(
        status(dbt, multipart, "Loaded", 4, 1, 2, blocked=True)["loaded_at"],
        recorded["multipart_finish"],
        "legacy multipart completion receipt",
    )
    open_request = {"name": name, "request_id": "r5"}
    status(dbt, open_request, "Writing", 5, 4, 1)
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}), old_history, "legacy JSON delta"
    )
    equal_json(
        dbt.operation("native_schema_columns"),
        [original_schema],
        "read-only operations leave the v0.2 schema unchanged",
    )
    for _ in range(2):
        equal_json(
            dbt.operation("mpzf_create_registered", {"name": name}),
            [{"object": name}],
            "idempotent v0.2 provisioning upgrade",
        )
    verify_generated_upgrade(dbt, name)
    verify_timestamp_schema(dbt, name)
    activated_at = {1: recorded["initial_activation"], 2: None}
    one_step_inbound = inbound_rows(
        definition, 3, "r3", records_for(paths[2]), recorded["queued"]
    )
    multipart_inbound = inbound_rows(definition, 4, "r4", records_for(paths[3]), None)
    open_inbound = inbound_rows(definition, 5, "r5", records_for(open_path)[:4], None)
    verify_state(
        dbt,
        definition,
        old_history[:-1],
        [*one_step_inbound, *multipart_inbound, *open_inbound],
        activated_at=activated_at,
    )
    dbt.operation("mpzf_activate", queued)
    activated_at[3] = status(dbt, queued, "Activated", 3, 2, 1)["activated_at"]
    verify_state(
        dbt,
        definition,
        stream(name, 0, 3)[:-1],
        [*multipart_inbound, *open_inbound],
        activated_at=activated_at,
    )
    dbt.operation("mpzf_activate", multipart)
    dbt.build(name, full_refresh=True)
    expected = stream(name, 0, 4)
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}),
        expected,
        "v0.2 migrated JSON delta",
    )
    verify_state(
        dbt, definition, expected[:-1], open_inbound, activated_at=activated_at
    )
    resume_legacy_multipart(dbt, definition, open_path, open_inbound, activated_at)
    print("DuckDB v0.2 migration recovered only recorded timestamps", flush=True)


def resume_legacy_multipart(dbt, definition, path, old_inbound, activated_at):
    name = definition["name"]
    seq = 5
    args = {"name": name, "request_id": "r5"}
    records = records_for(path)[4:]
    staged = [{**row, "row": ordinal} for ordinal, row in enumerate(records, 1)]
    raw_lines = path.read_bytes().splitlines(keepends=True)
    new_part = {
        **load_args(
            name, "r5", hashlib.sha256(b"".join(raw_lines[4:])).hexdigest(), "main"
        ),
        "part": 2,
    }
    receipt = {
        "object": name,
        "request_id": "r5",
        "seq": seq,
        "part": 2,
        "input_rows": len(records),
        "first_row": 5,
    }
    dbt.stage(definition, staged)
    (before_append,) = dbt.operation(
        "native_inbound_stamps", {"name": name, "seq": seq}
    )
    equal_json(before_append["stamps"], [None] * 4, "unknown legacy package stamps")
    equal_json(dbt.operation("mpzf_append_load", new_part), [receipt], "resumed append")
    stamp = inbound_package(
        dbt, name, seq, [None] * 4, len(records), before_append["now"]
    )
    dbt.operation("native_drop_stage", {"identifier": STAGE})
    equal_json(
        dbt.operation("mpzf_append_load", new_part), [receipt], "resumed append replay"
    )
    finish = {**args, "expected_parts": 2, "expected_rows": 7}
    (loaded,) = dbt.operation("mpzf_finish_load", finish)
    equal_json(loaded, status(dbt, args, "Loaded", seq, 7, 2), "resumed finish")
    equal_json(
        dbt.operation("mpzf_finish_load", finish), [loaded], "resumed finish replay"
    )
    verify_state(
        dbt,
        definition,
        stream(name, 0, seq - 1)[:-1],
        [*old_inbound, *inbound_rows(definition, seq, "r5", records, stamp)],
        activated_at=activated_at,
    )
    equal_json(
        dbt.operation("mpzf_activate", args),
        [
            {
                "object": name,
                "request_id": "r5",
                "seq": seq,
                "inserted_keys": 2,
                "updated_keys": 1,
                "deleted_keys": 0,
                "image_count": 4,
                "cursor": f"{name}@{seq}",
            }
        ],
        "resumed activation",
    )
    activated_at[seq] = status(dbt, args, "Activated", seq, 7, 2)["activated_at"]
    expected = stream(name, 0, seq)
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}), expected, "resumed JSON delta"
    )
    verify_state(dbt, definition, expected[:-1], activated_at=activated_at)


def verify_generated_upgrade(dbt, name):
    (dbt.project / "macros" / "generate_adso.sql").write_text(
        "{% macro generate_adso(name) %}\n"
        "{{ exceptions.raise_compiler_error('The consumer generator was selected') }}\n"
        "{% endmacro %}\n",
        encoding="utf-8",
    )
    current = dbt.generate(name)
    dbt.add_consumers(name)
    model = f"{name}__change_log_view"
    change_log = dbt.project / "models" / "adsos" / name / f"{model}.sql"
    consumer = f"{name}__change_log_consumer"
    (dbt.project / "models" / f"{consumer}.sql").write_text(
        f"{{{{ config(materialized='view', tags=['mpzf_adso_{name}']) }}}}\n"
        f"select * from {{{{ ref('{model}') }}}}\n",
        encoding="utf-8",
    )
    legacy = (
        f"{{{{ config(materialized='view', alias='{model}', tags=['mpzf_adso_{name}']) }}}}\n"
        "{% do mpzf.mpzf_guard_generated_view(this) %}\n\n"
        "select *\n"
        f"from {{{{ source('mpzf_{name}', 'change_log') }}}}\n"
    )
    edited = legacy + "-- consumer edit\n"
    change_log.write_text(edited, encoding="utf-8")
    dbt.generate(
        name,
        expected_error=(
            "already contains different files",
            "Keep the existing files in the model paths so downstream refs resolve",
            "dbt run-operation mpzf.generate_adso",
            "--log-format text",
        ),
    )
    equal_json(
        change_log.read_text(encoding="utf-8"), edited, "consumer edit preserved"
    )
    dbt.build(name)
    change_log.write_text(legacy, encoding="utf-8")
    equal_json(dbt.generate(name), current, "unchanged legacy bundle upgraded")

    change_log.write_text(legacy, encoding="utf-8")
    # Model the interrupted upgrade's on-disk state before the next dbt parse.
    change_log.rename(change_log.with_name(".mpzf-original-change-log"))
    equal_json(dbt.generate(name), current, "interrupted legacy bundle upgraded")
    installed = {
        filename: change_log.with_name(filename).stat() for filename in current
    }
    equal_json(dbt.generate(name), current, "recovered bundle remains current")
    for filename, original in installed.items():
        present = change_log.with_name(filename).stat()
        equal_json(
            [present.st_ino, present.st_mtime_ns],
            [original.st_ino, original.st_mtime_ns],
            f"regeneration leaves {filename} untouched",
        )
    dbt.build(name)
    dbt.verify_dependencies(name)
    graph = json.loads(
        (dbt.project / "target" / "manifest.json").read_text(encoding="utf-8")
    )
    prefix = "model.mpzf_native_tests."
    equal_json(
        graph["nodes"][f"{prefix}{consumer}"]["depends_on"]["nodes"],
        [f"{prefix}{model}"],
        "changelog consumer ref after recovery",
    )


def local_profile(project, *, schema="main"):
    project.joinpath("profiles.yml").write_text(
        "mpzf_native_local:\n  target: test\n  outputs:\n    test:\n"
        f"      type: duckdb\n      threads: 1\n      schema: {schema}\n"
        f"      path: {json.dumps(str(project / 'acceptance.duckdb'))}\n",
        encoding="utf-8",
    )
    return project


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check-fixtures",
        action="store_true",
        help="validate independent fixtures without dbt",
    )
    parser.add_argument("--dbt", default="dbt", help="dbt 2 executable")
    parser.add_argument(
        "--connection",
        metavar="PROFILE[:TARGET]",
        action="append",
        help="use a configured profile and optional target pointing at an empty test schema (repeatable)",
    )
    parser.add_argument(
        "--profiles-dir", type=Path, help="directory containing configured profiles.yml"
    )
    args = parser.parse_args()
    check_fixtures()
    if args.check_fixtures:
        return
    if args.connection is None:
        subprocess.run(
            [sys.executable, "-B", str(Path(__file__).with_name("test_generator.py"))],
            check=True,
        )
    executable = shutil.which(args.dbt)
    if executable is None:
        parser.error("dbt executable was not found")
    for connection in args.connection or ["mpzf_native_local"]:
        with tempfile.TemporaryDirectory(prefix="mpzf-native-") as temp:
            project = Path(temp)
            local = args.connection is None
            profile, _, target = connection.partition(":")
            profiles_dir = local_profile(project) if local else args.profiles_dir
            if profiles_dir is not None:
                profiles_dir = profiles_dir.resolve()
            dbt = Dbt(executable, project, profile, target, profiles_dir, local)
            dbt.run("deps")
            (warehouse,) = dbt.operation("native_preflight")
            print(f"Testing dbt with {warehouse['adapter']}", flush=True)
            final_states = [run_object(dbt, warehouse, name) for name in OBJECTS]
            dbt.build()
            for definition, expected_delta, activated_at in final_states:
                name = definition["name"]
                verify_state(
                    dbt, definition, expected_delta[:-1], activated_at=activated_at
                )
                equal_json(
                    dbt.operation("mpzf_delta", {"name": name}),
                    expected_delta,
                    f"{name} ordered history and checkpoint after all requests",
                )
            print("Cross-object isolation verified", flush=True)
            verify_lifecycle_features(
                dbt, warehouse, final_states[OBJECTS.index("line_notes")]
            )
            if local:
                verify_partial_restore(dbt, warehouse["schema"], STAGE)
                verify_delta_values(dbt, warehouse["schema"], STAGE)
                orders, history, activation_times = final_states[
                    OBJECTS.index("order_lines")
                ]
                checkpoint = int(history[-1]["cursor"].split("@")[1])
                verify_empty_cancellations(dbt, orders["name"], checkpoint)
                verify_sequence_limit(dbt, warehouse["schema"])
                verify_state(dbt, orders, history[:-1], activated_at=activation_times)
                print(
                    "DuckDB cancellation and sequence boundaries verified", flush=True
                )
            dbt.operation("native_drop_stage", {"identifier": STAGE})
            print(
                "Destination, cancellation and bounded export acceptance verified",
                flush=True,
            )
    if args.connection is None:
        for version in ("v1", "v02"):
            verify_local_upgrade(executable, version)
    print("Native dbt acceptance passed")


def verify_local_upgrade(executable, version):
    with tempfile.TemporaryDirectory(prefix=f"mpzf-native-{version}-") as temp:
        project = Path(temp)
        dbt = Dbt(
            executable,
            project,
            "mpzf_native_local",
            None,
            local_profile(project),
            True,
        )
        dbt.run("deps")
        (warehouse,) = dbt.operation("native_preflight")
        if version == "v1":
            verify_v1_upgrade(dbt, warehouse)
        else:
            verify_v02_upgrade(dbt)


if __name__ == "__main__":
    main()
