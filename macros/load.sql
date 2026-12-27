{% macro mpzf_receipt_sql(name, request_id) -%}
  select sha256, seq, input_rows, state, inserted_keys, updated_keys, deleted_keys, image_count
  from {{ mpzf.mpzf_relation('_mpzf_requests') }}
  where {{ mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) }}
    and {{ mpzf.mpzf_equal('request_id', mpzf.mpzf_literal(request_id)) }}
{%- endmacro %}

{% macro mpzf_saved_request(name, request_id) -%}
  {% set rows = run_query(mpzf.mpzf_receipt_sql(name, request_id)).rows %}
  {% if rows | length > 1 %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND duplicate request receipt for ' ~ name) }}
  {% endif %}
  {{ return(rows[0] if rows else none) }}
{%- endmacro %}

{% macro mpzf_load_result(name, request_id, row) -%}
  {% do mpzf.mpzf_emit({'object': name, 'request_id': request_id, 'seq': row[1] | int, 'input_rows': row[2] | int}) %}
{%- endmacro %}

{% macro mpzf_verify_stage(name, request_id, definition, database, schema, identifier) -%}
  {% set database = database if database is not none else target.database %}
  {% set expected = {'_mpzf_row': 'int64', '_mpzf_op': 'text'} %}
  {% for column in definition.columns %}
    {% do expected.update({column.name: column.type}) %}
  {% endfor %}
  {% set found = {} %}
  {% for row in mpzf.mpzf_column_info(database, schema, identifier) %}
    {% set column = row[0] %}
    {% set kind = expected.get(column) %}
    {% if kind is none %}
      {{ mpzf.mpzf_error('unexpected staged column ' ~ column ~ ' for ' ~ name ~ ' ' ~ request_id) }}
    {% elif not mpzf.mpzf_matches_type(row, kind) %}
      {{ mpzf.mpzf_error('staged column ' ~ column ~ ' must have type ' ~ kind ~ ' for ' ~ name ~ ' ' ~ request_id) }}
    {% endif %}
    {% do found.update({column: true}) %}
  {% endfor %}
  {% for column in expected %}
    {% if column not in found %}
      {{ mpzf.mpzf_error('missing staged column ' ~ column ~ ' for ' ~ name ~ ' ' ~ request_id) }}
    {% endif %}
  {% endfor %}
{%- endmacro %}

{% macro mpzf_sha256(sha256) -%}
  {% if sha256 is not string or not modules.re.fullmatch('[a-fA-F0-9]{64}', sha256) %}
    {{ mpzf.mpzf_error('sha256 must contain exactly 64 hexadecimal digits') }}
  {% endif %}
  {{ return(sha256 | lower) }}
{%- endmacro %}

{% macro mpzf_stage(name, request_id, definition, stage_schema, stage_identifier, stage_database) -%}
  {% if stage_identifier is not string or not stage_identifier or stage_schema is not string or not stage_schema
      or (stage_database is not none and (stage_database is not string or not stage_database)) %}
    {{ mpzf.mpzf_error('provide stage_schema and stage_identifier') }}
  {% endif %}
  {% set stage = mpzf.mpzf_relation(stage_identifier, stage_schema, stage_database) %}
  {% do mpzf.mpzf_verify_stage(name, request_id, definition, stage_database, stage_schema, stage_identifier) %}

  {{ return(stage) }}
{%- endmacro %}

{% macro mpzf_valid_record(definition) -%}
    coalesce((
      s."_mpzf_row" between 1 and 9223372036854775807
      and ({{ mpzf.mpzf_equal('s."_mpzf_op"', "'upsert'") }} or {{ mpzf.mpzf_equal('s."_mpzf_op"', "'delete'") }})
      {% for col in definition.columns %}
        {% set field = 's.' ~ mpzf.mpzf_q(col.name) %}
        {% if col.type == 'int64' and target.type == 'snowflake' %}
          and ({{ field }} is null or {{ field }} between -9223372036854775808 and 9223372036854775807)
        {% endif %}
        {% if col.name in definition.primary_key %}
          and {{ field }} is not null
        {% else %}
          and (not ({{ mpzf.mpzf_equal('s."_mpzf_op"', "'delete'") }}) or {{ field }} is null)
          {% if not col.nullable %}
            and (not ({{ mpzf.mpzf_equal('s."_mpzf_op"', "'upsert'") }}) or {{ field }} is not null)
          {% endif %}
        {% endif %}
      {% endfor %}
    ), false)
{%- endmacro %}

{% macro mpzf_stage_checks(stage, definition) -%}
  {% set invalid_stage %}
    select 1 from {{ stage }} s where not {{ mpzf.mpzf_valid_record(definition) }}
  {% endset %}
  {% set ordinals %}
    select 1 from {{ stage }} s
    having count(*) <> count(distinct s."_mpzf_row")
      or coalesce(max(s."_mpzf_row"), 0) <> count(*)
  {% endset %}
  {{ return([invalid_stage, ordinals]) }}
{%- endmacro %}

{% macro mpzf_assert_unused_sequence(name, request) -%}
  {# An incomplete restore can leave rows without their corresponding receipt.
     Check after allocation, while the guard and the counter update can roll back. #}
  {% set occupied %}
    select 1 from {{ mpzf.mpzf_relation(name ~ '__inbound') }} i
    join {{ mpzf.mpzf_relation('_mpzf_objects') }} o on i."_mpzf_seq" = o.last_load_seq
    where {{ mpzf.mpzf_equal('o.object_name', mpzf.mpzf_literal(name)) }}
  {% endset %}
  {{ mpzf.mpzf_assert('exists (select 1 from ' ~ request ~ ' r) or not exists (' ~ occupied ~ ')',
      'inbound rows already exist for the new sequence of ' ~ name, 'BACKEND') }}
{%- endmacro %}

{% macro mpzf_load(name, request_id, sha256, stage_schema=none, stage_identifier=none, stage_database=none) -%}
  {% do mpzf.mpzf_writer_supported() %}
  {% do mpzf.mpzf_request_id(request_id) %}
  {% set sha256 = mpzf.mpzf_sha256(sha256) %}
  {% set object_row = mpzf.mpzf_require_ready(name) %}
  {% set definition = fromjson(object_row[0]) %}
  {% do mpzf.mpzf_prepare_request_storage(name, definition, object_row[1]) %}
  {% set saved = mpzf.mpzf_saved_request(name, request_id) %}
  {% if saved is not none %}
    {% if saved[3] == 'Cancelled' %}
      {{ mpzf.mpzf_error(mpzf.mpzf_cancelled_request_error(name, request_id)) }}
    {% elif saved[0] is none %}
      {{ mpzf.mpzf_error('request was created by mpzf_begin_load: ' ~ name ~ ' ' ~ request_id) }}
    {% elif saved[0] != sha256 %}
      {{ mpzf.mpzf_error('request content differs for ' ~ name ~ ' ' ~ request_id) }}
    {% endif %}
    {% do mpzf.mpzf_load_result(name, request_id, saved) %}
    {{ return(none) }}
  {% endif %}
  {% set stage = mpzf.mpzf_stage(name, request_id, definition, stage_schema, stage_identifier, stage_database) %}
  {% set stage_checks = mpzf.mpzf_stage_checks(stage, definition) %}

  {% set objects = mpzf.mpzf_relation('_mpzf_objects') %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set inbound = mpzf.mpzf_relation(name ~ '__inbound') %}
  {% set object_filter = mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) %}
  {% set allocating = 'exists (select 1 from ' ~ objects ~ ' where ' ~ object_filter
      ~ " and state = 'Ready' and last_load_seq < 9223372036854775807)" %}
  {% set request = '(' ~ mpzf.mpzf_receipt_sql(name, request_id) ~ ')' %}
  {% set absent = 'not exists (select 1 from ' ~ request ~ ' mpzf_existing)' %}
  {% set conflicting %}
    select 1 from {{ request }} mpzf_existing where sha256 <> {{ mpzf.mpzf_literal(sha256) }}
  {% endset %}
  {% set allocate %}
    update {{ objects }} set last_load_seq = last_load_seq + 1
    where {{ object_filter }} and {{ absent }}
  {% endset %}
  {% set insert_rows %}
    insert into {{ inbound }} ("_mpzf_seq", "_mpzf_row", "_mpzf_op", "_mpzf_request_id",
      {{ mpzf.mpzf_column_list(definition.columns) }}, "_mpzf_received_at")
    select o.last_load_seq, s."_mpzf_row", s."_mpzf_op", {{ mpzf.mpzf_literal(request_id) }},
      {{ mpzf.mpzf_column_list(definition.columns, 's') }}, {{ mpzf.mpzf_event_time() }}
    from {{ stage }} s cross join {{ objects }} o
    where {{ mpzf.mpzf_equal('o.object_name', mpzf.mpzf_literal(name)) }} and {{ absent }}
  {% endset %}
  {% set register %}
    insert into {{ requests }} (object_name, request_id, seq, sha256, input_rows, state, started_at, loaded_at)
    select {{ mpzf.mpzf_literal(name) }}, {{ mpzf.mpzf_literal(request_id) }}, batch.last_load_seq,
      {{ mpzf.mpzf_literal(sha256) }}, batch.input_rows, 'Loaded', batch.received_at, batch.received_at
    from (
      select o.last_load_seq, count(i."_mpzf_row") as input_rows,
        coalesce(min(i."_mpzf_received_at"), {{ mpzf.mpzf_event_time() }}) as received_at
      from {{ objects }} o left join {{ inbound }} i on i."_mpzf_seq" = o.last_load_seq
      where {{ mpzf.mpzf_equal('o.object_name', mpzf.mpzf_literal(name)) }} and {{ absent }}
      group by o.last_load_seq
    ) batch
  {% endset %}
  {% do mpzf.mpzf_transaction([
    mpzf.mpzf_guard(), mpzf.mpzf_guard_check(),
    mpzf.mpzf_assert_not_cancelled(name, request_id, request),
    mpzf.mpzf_assert('not (' ~ absent ~ ') or ' ~ allocating,
      'object is not ready or request sequence exhausted: ' ~ name),
    mpzf.mpzf_assert('not exists (select 1 from ' ~ request ~ ' r where sha256 is null)',
        'request was created by mpzf_begin_load: ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert('not exists (' ~ conflicting ~ ')', 'request content differs for ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert('not (' ~ absent ~ ') or not exists (' ~ stage_checks[0] ~ ')',
        'invalid staged record type, operation or value for ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert('not (' ~ absent ~ ') or not exists (' ~ stage_checks[1] ~ ')',
        'stage ordinals must be unique and contiguous from one for ' ~ name ~ ' ' ~ request_id),
    allocate, mpzf.mpzf_assert_unused_sequence(name, request), insert_rows, register
  ]) %}
  {% do mpzf.mpzf_load_result(name, request_id, mpzf.mpzf_saved_request(name, request_id)) %}
{%- endmacro %}
