"""Verify that unrelated rows from a partial restore cannot enter an empty delivery."""

import hashlib
from contextlib import contextmanager

from validate_fixtures import equal_json, footer, manifest


@contextmanager
def restore_fault(dbt, fault):
    dbt.operation("native_restore_fault", {"fault": fault})
    try:
        yield
    finally:
        dbt.operation("native_restore_fault", {"fault": fault, "restore": True})


def verify_partial_restore(dbt, schema, stage_identifier):
    name = "restored"
    definition = {**manifest("order_lines"), "name": name}
    dbt.operation("mpzf_create", definition)
    dbt.stage(definition, [])
    stage = {
        "stage_schema": schema,
        "stage_identifier": stage_identifier,
        "sha256": hashlib.sha256(b"").hexdigest(),
    }
    first = {"name": name, "request_id": "r1"}
    with restore_fault(dbt, "inbound"):
        for operation, args in (
            ("mpzf_load", {**first, **stage}),
            ("mpzf_begin_load", first),
        ):
            dbt.operation(
                operation,
                args,
                expected_error=("MPZF_BACKEND", "inbound rows already exist"),
            )
            dbt.operation(
                "mpzf_request_status", first, expected_error="unknown request"
            )

    (writing,) = dbt.operation("mpzf_begin_load", first)
    equal_json(writing["seq"], 1, "failed allocations left the counter unchanged")
    append = {**first, **stage, "part": 1}
    with restore_fault(dbt, "inbound"):
        dbt.operation(
            "mpzf_append_load",
            append,
            expected_error=("MPZF_BACKEND", "inbound rows exceed the recorded offset"),
        )
        equal_json(dbt.operation("mpzf_request_status", first), [writing], "no append")
        equal_json(
            dbt.operation("native_request_parts", first), [[]], "no part receipt"
        )
    (part,) = dbt.operation("mpzf_append_load", append)
    equal_json(part["input_rows"], 0, "empty part retry")
    cancellation = {**first, "reason": "withdrawn"}
    with restore_fault(dbt, "foreign"):
        before = dbt.operation("native_read", definition)
        receipt = dbt.operation("mpzf_request_status", first)
        dbt.operation(
            "mpzf_cancel_load",
            cancellation,
            expected_error=("MPZF_BACKEND", "inbound rows do not match request"),
        )
        equal_json(dbt.operation("native_read", definition), before, "foreign row kept")
        equal_json(dbt.operation("mpzf_request_status", first), receipt, "still open")
    dbt.operation("mpzf_cancel_load", cancellation)

    second = {"name": name, "request_id": "r2"}
    dbt.operation("mpzf_load", {**second, **stage})
    receipt = dbt.operation("mpzf_request_status", second)
    for fault, error in (
        ("loaded", "change log already contains unpublished images"),
        ("cancelled", "change log already contains unpublished images"),
        ("counter", "request sequence is outside the pending range"),
    ):
        with restore_fault(dbt, fault):
            before = dbt.operation("native_read", definition)
            dbt.operation(
                "mpzf_activate", second, expected_error=("MPZF_BACKEND", error)
            )
            equal_json(dbt.operation("native_read", definition), before, fault)
            equal_json(dbt.operation("mpzf_request_status", second), receipt, fault)
            equal_json(
                dbt.operation("mpzf_delta", {"name": name}), [footer(name, 0)], fault
            )
    (activated,) = dbt.operation("mpzf_activate", second)
    equal_json(activated["image_count"], 0, "no stray changes on retry")
    equal_json(
        dbt.operation("mpzf_delta", {"name": name}), [footer(name, 2)], "empty retry"
    )
    equal_json(
        dbt.operation("native_read", definition),
        [{"active": [], "images": [], "inbound": []}],
        "no orphan became active",
    )
