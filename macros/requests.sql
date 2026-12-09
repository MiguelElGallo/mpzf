{% macro mpzf_request_filter(name, request_id, alias=none) -%}
  {% set prefix = alias ~ '.' if alias else '' %}
  {{ mpzf.mpzf_equal(prefix ~ 'object_name', mpzf.mpzf_literal(name)) }}
    and {{ mpzf.mpzf_equal(prefix ~ 'request_id', mpzf.mpzf_literal(request_id)) }}
{%- endmacro %}

{% macro mpzf_pending_seq_sql(name) -%}
  select min(seq) from {{ mpzf.mpzf_relation('_mpzf_requests') }}
  where {{ mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) }} and state in ('Writing', 'Loaded')
{%- endmacro %}

{% macro mpzf_utc_timestamp(field) -%}
  {% if target.type == 'snowflake' %}
    to_varchar(convert_timezone('UTC', {{ field }}), 'YYYY-MM-DD"T"HH24:MI:SS.FF6"Z"')
  {% else %}
    strftime({{ field }} at time zone 'UTC', '%Y-%m-%dT%H:%M:%S.%fZ')
  {% endif %}
{%- endmacro %}

{% macro mpzf_request_status_result(name, request_id, time_columns=none, multipart=true) -%}
  {% set sql %}
    select r.seq, r.state, r.input_rows,
      {% if multipart %}
        case when r.sha256 is null then (
          select count(*) from {{ mpzf.mpzf_relation('_mpzf_request_parts') }} p
          where {{ mpzf.mpzf_request_filter(name, request_id, 'p') }}
        ) else 1 end as parts,
      {% else %}
        1 as parts,
      {% endif %}
      {% for column in ['started_at', 'loaded_at', 'activated_at'] %}
        {% if time_columns is none or column in time_columns %}
          {{ mpzf.mpzf_utc_timestamp('r.' ~ column) }},
        {% else %}
          cast(null as varchar),
        {% endif %}
      {% endfor %}
      r.state = 'Loaded' and r.seq = ({{ mpzf.mpzf_pending_seq_sql(name) }}) as ready_to_activate
    from {{ mpzf.mpzf_relation('_mpzf_requests') }} r
    where {{ mpzf.mpzf_request_filter(name, request_id, 'r') }}
  {% endset %}
  {% set rows = run_query(sql).rows %}
  {% if rows | length > 1 %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND duplicate request receipt for ' ~ name) }}
  {% elif not rows %}
    {{ mpzf.mpzf_error('unknown request ' ~ name ~ ' ' ~ request_id) }}
  {% endif %}
  {% set row = rows[0] %}
  {% do mpzf.mpzf_emit({'object': name, 'request_id': request_id, 'seq': row[0] | int,
    'state': row[1], 'input_rows': row[2] | int, 'parts': row[3] | int,
    'started_at': row[4], 'loaded_at': row[5], 'activated_at': row[6],
    'ready_to_activate': row[7]}) %}
{%- endmacro %}

{% macro mpzf_request_status(name, request_id) -%}
  {% do mpzf.mpzf_request_id(request_id) %}
  {% do mpzf.mpzf_require_ready(name) %}
  {% set columns = {} %}
  {% for column in mpzf.mpzf_column_info(target.database, target.schema, '_mpzf_requests') %}
    {% do columns.update({column[0] | lower: column}) %}
  {% endfor %}
  {# Both migrations install the parts table before a nullable checksum is visible. #}
  {% do mpzf.mpzf_request_status_result(name, request_id, columns, columns['sha256'][4] == 'YES') %}
{%- endmacro %}

{% macro mpzf_begin_load(name, request_id) -%}
  {% do mpzf.mpzf_writer_supported() %}
  {% do mpzf.mpzf_request_id(request_id) %}
  {% set object_row = mpzf.mpzf_require_ready(name) %}
  {% do mpzf.mpzf_prepare_request_storage(name, fromjson(object_row[0]), object_row[1]) %}
  {% set objects = mpzf.mpzf_relation('_mpzf_objects') %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set object_filter = mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) %}
  {% set request = '(' ~ mpzf.mpzf_receipt_sql(name, request_id) ~ ')' %}
  {% set exists = 'exists (select 1 from ' ~ request ~ ' r)' %}
  {% set one_shot = 'exists (select 1 from ' ~ request ~ ' r where sha256 is not null)' %}
  {% set allocate %}
    update {{ objects }} set last_load_seq = last_load_seq + 1
    where {{ object_filter }} and not {{ exists }}
  {% endset %}
  {% set register %}
    insert into {{ requests }} (object_name, request_id, seq, input_rows, state, started_at)
    select {{ mpzf.mpzf_literal(name) }}, {{ mpzf.mpzf_literal(request_id) }}, last_load_seq, 0,
      'Writing', current_timestamp
    from {{ objects }} where {{ object_filter }} and not {{ exists }}
  {% endset %}
  {% do mpzf.mpzf_transaction([
    mpzf.mpzf_guard(), mpzf.mpzf_guard_check(),
    mpzf.mpzf_assert('not ' ~ one_shot, 'request was created by mpzf_load: ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert(exists ~ ' or exists (select 1 from ' ~ objects ~ ' where ' ~ object_filter
      ~ " and state = 'Ready' and last_load_seq < 9223372036854775807)",
      'object is not ready or request sequence exhausted: ' ~ name),
    allocate, register
  ]) %}
  {% do mpzf.mpzf_request_status_result(name, request_id) %}
{%- endmacro %}

{% macro mpzf_part_sql(name, request_id, part) -%}
  select sha256, input_rows, first_row
  from {{ mpzf.mpzf_relation('_mpzf_request_parts') }}
  where {{ mpzf.mpzf_request_filter(name, request_id) }} and part = {{ part }}
{%- endmacro %}

{% macro mpzf_saved_part(sql, name, request_id) -%}
  {% set rows = run_query(sql).rows %}
  {% if rows | length > 1 %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND duplicate part receipt for ' ~ name ~ ' ' ~ request_id) }}
  {% endif %}
  {{ return(rows[0] if rows else none) }}
{%- endmacro %}

{% macro mpzf_part_result(name, request_id, seq, part, row) -%}
  {% do mpzf.mpzf_emit({'object': name, 'request_id': request_id, 'seq': seq | int, 'part': part,
    'input_rows': row[1] | int, 'first_row': row[2] | int if row[2] is not none else none}) %}
{%- endmacro %}

{% macro mpzf_append_load(name, request_id, part, sha256, stage_schema=none, stage_identifier=none, stage_database=none) -%}
  {% do mpzf.mpzf_writer_supported() %}
  {% do mpzf.mpzf_request_id(request_id) %}
  {% set part = mpzf.mpzf_integer(part, 'part', 1) %}
  {% set sha256 = mpzf.mpzf_sha256(sha256) %}
  {% set object_row = mpzf.mpzf_require_ready(name) %}
  {% set definition = fromjson(object_row[0]) %}
  {% do mpzf.mpzf_prepare_request_storage(name, definition, object_row[1]) %}
  {% set saved = mpzf.mpzf_saved_request(name, request_id) %}
  {% if saved is none %}
    {{ mpzf.mpzf_error('unknown request ' ~ name ~ ' ' ~ request_id) }}
  {% elif saved[0] is not none %}
    {{ mpzf.mpzf_error('request was created by mpzf_load: ' ~ name ~ ' ' ~ request_id) }}
  {% endif %}
  {% set part_sql = mpzf.mpzf_part_sql(name, request_id, part) %}
  {% set receipt = mpzf.mpzf_saved_part(part_sql, name, request_id) %}
  {% set digest_error = 'part content differs for ' ~ name ~ ' ' ~ request_id ~ ' part ' ~ part %}
  {% set closed_error = 'request input is already complete: ' ~ name ~ ' ' ~ request_id %}
  {% if receipt is not none %}
    {% if receipt[0] != sha256 %}
      {{ mpzf.mpzf_error(digest_error) }}
    {% endif %}
    {% do mpzf.mpzf_part_result(name, request_id, saved[1], part, receipt) %}
    {{ return(none) }}
  {% elif saved[3] != 'Writing' %}
    {{ mpzf.mpzf_error(closed_error) }}
  {% endif %}

  {% set stage = mpzf.mpzf_stage(name, request_id, definition, stage_schema, stage_identifier, stage_database) %}
  {% set stage_checks = mpzf.mpzf_stage_checks(stage, definition) %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set parts = mpzf.mpzf_relation('_mpzf_request_parts') %}
  {% set inbound = mpzf.mpzf_relation(name ~ '__inbound') %}
  {% set request_filter = mpzf.mpzf_request_filter(name, request_id) %}
  {% set request = '(' ~ mpzf.mpzf_receipt_sql(name, request_id) ~ ')' %}
  {% set retry = 'exists (select 1 from (' ~ part_sql ~ ') p)' %}
  {% set previous = mpzf.mpzf_part_sql(name, request_id, part - 1) %}
  {% set conflicting = 'exists (select 1 from (' ~ part_sql ~ ') p where sha256 <> ' ~ mpzf.mpzf_literal(sha256) ~ ')' %}
  {% set insert_rows %}
    insert into {{ inbound }} ("_mpzf_seq", "_mpzf_row", "_mpzf_op", "_mpzf_request_id",
      {{ mpzf.mpzf_column_list(definition.columns) }}, "_mpzf_received_at")
    select r.seq, r.input_rows + s."_mpzf_row", s."_mpzf_op", {{ mpzf.mpzf_literal(request_id) }},
      {{ mpzf.mpzf_column_list(definition.columns, 's') }}, {{ mpzf.mpzf_event_time() }}
    from {{ stage }} s cross join {{ request }} r where not {{ retry }}
  {% endset %}
  {% set part_rows %}
    select count(*) as input_rows, min(i."_mpzf_row") as first_row
    from {{ inbound }} i join {{ request }} r on i."_mpzf_seq" = r.seq and i."_mpzf_row" > r.input_rows
  {% endset %}
  {% set register_part %}
    insert into {{ parts }} (object_name, request_id, part, sha256, input_rows, first_row)
    select {{ mpzf.mpzf_literal(name) }}, {{ mpzf.mpzf_literal(request_id) }}, {{ part }},
      {{ mpzf.mpzf_literal(sha256) }}, p.input_rows, p.first_row
    from ({{ part_rows }}) p where not {{ retry }}
  {% endset %}
  {% set advance %}
    update {{ requests }}
    set input_rows = input_rows + (select p.input_rows from ({{ part_sql }}) p)
    where {{ request_filter }} and state = 'Writing'
      and input_rows = (select p.first_row - 1 from ({{ part_sql }}) p)
  {% endset %}
  {% do mpzf.mpzf_transaction([
    mpzf.mpzf_guard(), mpzf.mpzf_guard_check(),
    mpzf.mpzf_assert('not ' ~ conflicting, digest_error),
    mpzf.mpzf_assert(retry ~ ' or exists (select 1 from ' ~ request ~ " r where state = 'Writing' and sha256 is null)", closed_error),
    mpzf.mpzf_assert(retry ~ ' or ' ~ part ~ ' = 1 or exists (select 1 from (' ~ previous ~ ') p)',
      'part must follow the preceding committed part for ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert(retry ~ ' or not exists (' ~ stage_checks[0] ~ ')',
      'invalid staged record type, operation or value for ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert(retry ~ ' or not exists (' ~ stage_checks[1] ~ ')',
      'stage ordinals must be unique and contiguous from one for ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert(retry ~ ' or (select input_rows from ' ~ request ~ ' r) <= 9223372036854775807 - (select count(*) from ' ~ stage ~ ')',
      'request row ordinal overflow for ' ~ name ~ ' ' ~ request_id),
    insert_rows, register_part, advance
  ]) %}
  {% do mpzf.mpzf_part_result(name, request_id, saved[1], part, mpzf.mpzf_saved_part(part_sql, name, request_id)) %}
{%- endmacro %}

{% macro mpzf_finish_load(name, request_id, expected_parts, expected_rows) -%}
  {% do mpzf.mpzf_writer_supported() %}
  {% do mpzf.mpzf_request_id(request_id) %}
  {% set expected_parts = mpzf.mpzf_integer(expected_parts, 'expected_parts') %}
  {% set expected_rows = mpzf.mpzf_integer(expected_rows, 'expected_rows') %}
  {% set object_row = mpzf.mpzf_require_ready(name) %}
  {% do mpzf.mpzf_prepare_request_storage(name, fromjson(object_row[0]), object_row[1]) %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set parts = mpzf.mpzf_relation('_mpzf_request_parts') %}
  {% set inbound = mpzf.mpzf_relation(name ~ '__inbound') %}
  {% set request_filter = mpzf.mpzf_request_filter(name, request_id) %}
  {% set request = '(' ~ mpzf.mpzf_receipt_sql(name, request_id) ~ ')' %}
  {% set writing = "(select seq from " ~ request ~ " r where state = 'Writing')" %}
  {% set part_totals %}
    select count(*) = {{ expected_parts }} and coalesce(sum(input_rows), 0) = {{ expected_rows }}
    from {{ parts }} where {{ request_filter }}
  {% endset %}
  {% set inbound_totals %}
    select count(*) = {{ expected_rows }}
      and count(distinct "_mpzf_row") = {{ expected_rows }}
      and coalesce(min("_mpzf_row"), 1) = 1 and coalesce(max("_mpzf_row"), 0) = {{ expected_rows }}
      and count(case when {{ mpzf.mpzf_equal('"_mpzf_request_id"', mpzf.mpzf_literal(request_id)) }}
        then 1 end) = {{ expected_rows }}
    from {{ inbound }} where "_mpzf_seq" = {{ writing }}
  {% endset %}
  {% set mark %}
    update {{ requests }} set state = 'Loaded', loaded_at = current_timestamp
    where {{ request_filter }} and state = 'Writing'
  {% endset %}
  {% do mpzf.mpzf_transaction([
    mpzf.mpzf_guard(), mpzf.mpzf_guard_check(),
    mpzf.mpzf_assert('exists (select 1 from ' ~ request ~ ' r)', 'unknown request ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert('exists (select 1 from ' ~ request ~ ' r where sha256 is null)',
      'request was created by mpzf_load: ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert('(select input_rows from ' ~ request ~ ' r) = ' ~ expected_rows ~ ' and (' ~ part_totals ~ ')',
      'request parts or rows differ from expected totals for ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert(writing ~ ' is null or (' ~ inbound_totals ~ ')',
      'inbound rows do not match request totals for ' ~ name ~ ' ' ~ request_id, 'BACKEND'),
    mark
  ]) %}
  {% do mpzf.mpzf_request_status_result(name, request_id) %}
{%- endmacro %}
