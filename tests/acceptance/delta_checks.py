"""Check the JSON representation of values that vary across adapters."""

import hashlib
import json

from validate_fixtures import equal_json, footer


def verify_delta_values(dbt, schema, stage_identifier):
    name = "fractional_rates"
    definition = {
        "name": name,
        "primary_key": ["id"],
        "columns": [
            {"name": "id", "type": "int64"},
            {"name": "rate", "type": "decimal(1,1)"},
            {"name": "ratio", "type": "decimal(37,37)", "nullable": True},
            {"name": "note", "type": "text"},
        ],
    }
    dbt.operation("mpzf_create", definition)
    separators = "next\x85line\u2028paragraph\u2029end"
    literal = r"next\u0085line\u2028paragraph\u2029end"
    values = [
        ("0.0", None, separators),
        ("0.9", "0." + "9" * 37, literal),
        ("-0.1", "-0." + "0" * 36 + "1", "-.1"),
        ("0.1", "0." + "0" * 37, ".1"),
    ]
    records = [
        {
            "row": i,
            "op": "upsert",
            "data": {"id": i, "rate": rate, "ratio": ratio, "note": note},
        }
        for i, (rate, ratio, note) in enumerate(values, 1)
    ]
    dbt.stage(definition, records)
    request = {"name": name, "request_id": separators}
    dbt.operation(
        "mpzf_load",
        {
            **request,
            "stage_schema": schema,
            "stage_identifier": stage_identifier,
            "sha256": hashlib.sha256(json.dumps(records).encode()).hexdigest(),
        },
    )
    (activated,) = dbt.operation("mpzf_activate", request)
    equal_json(activated["request_id"], separators, "Unicode request ID")
    *changes, checkpoint = dbt.operation("mpzf_delta", {"name": name})
    equal_json(checkpoint, footer(name, 1), "fractional rates checkpoint")
    equal_json(
        [image["data"] for image in changes],
        [record["data"] for record in records],
        "exact fractional values, typed nulls and text separators",
    )

    # Literal escape sequences must identify a separate request.
    other = {"name": name, "request_id": literal}
    dbt.operation("mpzf_begin_load", other)
    (cancelled,) = dbt.operation("mpzf_cancel_load", {**other, "reason": separators})
    equal_json(cancelled["request_id"], literal, "literal backslash request ID")
    equal_json(cancelled["cancel_reason"], separators, "Unicode cancellation reason")
    equal_json(dbt.operation("mpzf_request_status", other), [cancelled], "audit read")
