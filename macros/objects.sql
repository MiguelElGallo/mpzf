{% macro mpzf_object_row(name, required=true) -%}
  {% do mpzf.mpzf_identifier(name, 'object name') %}
  {% set sql %}
    select definition, owner_token, state, last_load_seq, checkpoint
    from {{ mpzf.mpzf_relation('_mpzf_objects') }}
    where {{ mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) }}
  {% endset %}
  {% set rows = run_query(sql).rows %}
  {% if rows | length > 1 %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND multiple catalog entries for ' ~ name) }}
  {% elif required and not rows %}
    {{ mpzf.mpzf_error('unknown object ' ~ name) }}
  {% endif %}
  {{ return(rows[0] if rows else none) }}
{%- endmacro %}

{% macro mpzf_require_ready(name) -%}
  {% set row = mpzf.mpzf_object_row(name) %}
  {% if row[2] != 'Ready' %}
    {{ mpzf.mpzf_error('object is still being created: ' ~ name) }}
  {% endif %}
  {{ return(row) }}
{%- endmacro %}

{% macro mpzf_describe(name) -%}
  {% set row = mpzf.mpzf_require_ready(name) %}
  {% do mpzf.mpzf_emit(fromjson(row[0])) %}
{%- endmacro %}

{% macro mpzf_column_list(columns, alias=none) -%}
  {% for column in columns -%}
    {% if alias %}{{ alias }}.{% endif %}{{ mpzf.mpzf_q(column.name) }}{% if not loop.last %}, {% endif %}
  {%- endfor %}
{%- endmacro %}

{% macro mpzf_physical_tables(definition) -%}
  {% set tables = {} %}
  {% set number = mpzf.mpzf_type('int64') %}
  {% set string = mpzf.mpzf_type('text') %}
  {% for suffix in ['inbound', 'active', 'change_log'] %}
    {% set identifier = definition.name ~ '__' ~ suffix %}
    {% set body %}
      (
      {% if suffix != 'active' %}
        "_mpzf_seq" {{ number }} not null,
        "_mpzf_row" {{ number }} not null,
        {% if suffix == 'inbound' %}
          "_mpzf_op" {{ string }} not null,
        {% else %}
          "_mpzf_part" {{ number }} not null,
          "_mpzf_image" {{ string }} not null,
        {% endif %}
      {% endif %}
      {% for column in definition.columns %}
        {{ mpzf.mpzf_q(column.name) }} {{ mpzf.mpzf_type(column.type) }}
          {% if column.name in definition.primary_key or (suffix != 'inbound' and not column.nullable) %} not null{% endif %},
      {% endfor %}
      {% if suffix == 'inbound' %}
        "_mpzf_request_id" {{ string }} not null,
        "_mpzf_received_at" {{ mpzf.mpzf_request_time_type() }},
      {% elif suffix == 'active' %}
        "_mpzf_last_changed_at" {{ mpzf.mpzf_request_time_type() }},
      {% endif %}
      primary key (
        {% for key in mpzf.mpzf_table_primary_key(definition, identifier) %}
          {{ mpzf.mpzf_q(key) }}{% if not loop.last %}, {% endif %}
        {% endfor %}
      ))
    {% endset %}
    {% do tables.update({identifier: body}) %}
  {% endfor %}
  {{ return(tables) }}
{%- endmacro %}

{% macro mpzf_table_primary_key(definition, table) -%}
  {% if table == definition.name ~ '__active' %}
    {{ return(definition.primary_key) }}
  {% elif table == definition.name ~ '__inbound' %}
    {{ return(['_mpzf_seq', '_mpzf_row']) }}
  {% endif %}
  {{ return(['_mpzf_seq', '_mpzf_row', '_mpzf_part']) }}
{%- endmacro %}

{% macro duckdb__mpzf_read_primary_key(table) -%}
  {% set sql %}
    select unnest(constraint_column_names)
    from duckdb_constraints()
    where database_name = {{ mpzf.mpzf_literal(target.database) }}
      and schema_name = {{ mpzf.mpzf_literal(target.schema) }}
      and table_name = {{ mpzf.mpzf_literal(table) }}
      and constraint_type = 'PRIMARY KEY'
  {% endset %}
  {% set keys = [] %}
  {% for row in run_query(sql).rows %}
    {% do keys.append(row[0]) %}
  {% endfor %}
  {{ return(keys) }}
{%- endmacro %}

{% macro snowflake__mpzf_read_primary_key(table) -%}
  {% set result = run_query('show primary keys in table ' ~ mpzf.mpzf_relation(table)) %}
  {% set key_rows = {} %}
  {% for row in result.rows %}
    {% do key_rows.update({row[5] | int: row[4]}) %}
  {% endfor %}
  {% set keys = [] %}
  {% for _, column in key_rows | dictsort %}
    {% do keys.append(column) %}
  {% endfor %}
  {{ return(keys) }}
{%- endmacro %}

{% macro mpzf_verify_primary_keys(tables, definition) -%}
  {% for table in tables %}
    {% set actual_key = adapter.dispatch('mpzf_read_primary_key', 'mpzf')(table) %}
    {% if actual_key != mpzf.mpzf_table_primary_key(definition, table) %}
      {{ mpzf.mpzf_error('incompatible physical primary key on ' ~ table) }}
    {% endif %}
  {% endfor %}
{%- endmacro %}

{% macro mpzf_verify_ownership(names, owner_token) -%}
  {% set comments = mpzf.mpzf_comments(names) %}
  {% for identifier in names %}
    {% if comments.get(identifier) != owner_token %}
      {{ mpzf.mpzf_error('unmanaged or missing physical table: ' ~ identifier) }}
    {% endif %}
  {% endfor %}
{%- endmacro %}

{% macro mpzf_verify_columns(names, definition, layouts) -%}
  {% for table in names %}
    {% set expected = {} %}
    {% if table != definition.name ~ '__active' %}
      {% do expected.update({'_mpzf_seq': ['int64', 'NO'], '_mpzf_row': ['int64', 'NO']}) %}
      {% if table == definition.name ~ '__inbound' %}
        {% do expected.update({'_mpzf_op': ['text', 'NO'], '_mpzf_request_id': ['text', 'NO'],
                               '_mpzf_received_at': ['timestamp_tz', 'YES']}) %}
      {% else %}
        {% do expected.update({'_mpzf_part': ['int64', 'NO'], '_mpzf_image': ['text', 'NO']}) %}
      {% endif %}
    {% else %}
      {% do expected.update({'_mpzf_last_changed_at': ['timestamp_tz', 'YES']}) %}
    {% endif %}
    {% for column in definition.columns %}
      {% set nullable = column.name not in definition.primary_key and (column.nullable or table == definition.name ~ '__inbound') %}
      {% do expected.update({column.name: [column.type, 'YES' if nullable else 'NO']}) %}
    {% endfor %}
    {% set actual = layouts[table] %}
    {% if actual | length != expected | length %}
      {{ mpzf.mpzf_error('unexpected physical table shape: ' ~ table) }}
    {% endif %}
    {% for column in actual %}
      {% set spec = expected.get(column[0]) %}
      {% if spec is none or not mpzf.mpzf_matches_type(column, spec[0], strict_int64=true) or column[4] != spec[1] %}
        {{ mpzf.mpzf_error('incompatible physical column ' ~ table ~ '.' ~ column[0]) }}
      {% endif %}
    {% endfor %}

  {% endfor %}
{%- endmacro %}

{% macro mpzf_prepare_inbound_request_ids(name, identifier, request_column) -%}
  {% if request_column is not none %}
    {% if not mpzf.mpzf_matches_type(request_column, 'text') %}
      {{ exceptions.raise_compiler_error('MPZF_BACKEND incompatible physical column ' ~ identifier ~ '._mpzf_request_id') }}
    {% elif request_column[4] == 'NO' %}
      {{ return(none) }}
    {% endif %}
  {% endif %}
  {% set inbound = mpzf.mpzf_relation(identifier) %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set object_filter = mpzf.mpzf_equal('r.object_name', mpzf.mpzf_literal(name)) %}
  {% set invalid_mapping %}
    select 1
    from {{ inbound }} i
    left join (
      select r.seq, count(*) as receipt_count from {{ requests }} r
      where {{ object_filter }} group by r.seq
    ) r on i."_mpzf_seq" = r.seq
    where coalesce(r.receipt_count, 0) <> 1
  {% endset %}
  {% set update_rows %}
    update {{ inbound }} set "_mpzf_request_id" = r.request_id
    from {{ requests }} r
    where {{ object_filter }} and "_mpzf_seq" = r.seq
      and "_mpzf_request_id" is null
  {% endset %}
  {% set mismatched %}
    select 1 from {{ inbound }} i join {{ requests }} r
      on i."_mpzf_seq" = r.seq and {{ object_filter }}
    where i."_mpzf_request_id" is not null
      and not ({{ mpzf.mpzf_equal('i."_mpzf_request_id"', 'r.request_id') }})
  {% endset %}
  {% set mapping_check = mpzf.mpzf_assert('not exists (' ~ invalid_mapping ~ ')',
      'unresolved or ambiguous inbound request for ' ~ name, 'BACKEND') %}
  {% set match_check = mpzf.mpzf_assert('not exists (' ~ mismatched ~ ')',
      'inconsistent inbound request ID for ' ~ name, 'BACKEND') %}
  {% set add_column = 'alter table ' ~ inbound ~ ' add column if not exists "_mpzf_request_id" ' ~ mpzf.mpzf_type('text') %}
  {% set enforce_column = 'alter table ' ~ inbound ~ ' alter column "_mpzf_request_id" set not null' %}
  {% set guarded = [mpzf.mpzf_guard(), mpzf.mpzf_guard_check(), mapping_check] %}
  {% if target.type == 'duckdb' %}
    {% do mpzf.mpzf_transaction(guarded + [add_column, match_check, update_rows]) %}
    {# DuckDB cannot alter the constraint while the backfill updates are pending. #}
    {% do mpzf.mpzf_transaction([mpzf.mpzf_guard(), mpzf.mpzf_guard_check(), enforce_column]) %}
  {% else %}
    {% if request_column is none %}
      {# Snowflake DDL commits independently. Validate before adding the column,
         then recheck in the transaction that populates it. #}
      {% if run_query('select 1 where exists (' ~ invalid_mapping ~ ')').rows %}
        {{ exceptions.raise_compiler_error('MPZF_BACKEND unresolved or ambiguous inbound request for ' ~ name) }}
      {% endif %}
      {% do run_query(add_column) %}
    {% endif %}
    {% do mpzf.mpzf_transaction(guarded + [match_check, update_rows]) %}
    {% do run_query(enforce_column) %}
  {% endif %}
{%- endmacro %}

{% macro mpzf_create(name, primary_key, columns) -%}
  {% do mpzf.mpzf_writer_supported() %}
  {% set definition = mpzf.mpzf_definition(name, primary_key, columns) %}
  {% set canonical = tojson(definition) %}
  {% do mpzf.mpzf_bootstrap() %}
  {% set tables = mpzf.mpzf_physical_tables(definition) %}
  {% do adapter.dispatch('mpzf_create_object', 'mpzf')(name, canonical, tables, definition) %}
  {% do mpzf.mpzf_emit({'object': name}) %}
{%- endmacro %}

{% macro duckdb__mpzf_create_object(name, canonical, tables, definition) -%}
  {% set existing = mpzf.mpzf_object_row(name, false) %}
  {% if existing is not none %}
    {% if existing[0] != canonical or existing[2] != 'Ready' %}
      {{ mpzf.mpzf_error('incompatible definition for ' ~ name) }}
    {% endif %}
    {% do mpzf.mpzf_prepare_request_storage(name, definition, existing[1]) %}
    {% do mpzf.mpzf_verify_primary_keys(tables, definition) %}
    {{ return(none) }}
  {% endif %}
  {% set occupied = mpzf.mpzf_comments(tables.keys() | list) %}
  {% if occupied %}
    {{ mpzf.mpzf_error('unmanaged physical table: ' ~ (occupied.keys() | list | first)) }}
  {% endif %}
  {% set marker = 'mpzf object v1 ' ~ invocation_id %}
  {% set ddl = [mpzf.mpzf_guard(), mpzf.mpzf_guard_check()] %}
  {% for identifier, body in tables.items() %}
    {% set relation = mpzf.mpzf_relation(identifier) %}
    {% do ddl.append('create table ' ~ relation ~ body) %}
    {% do ddl.append('comment on table ' ~ relation ~ ' is ' ~ mpzf.mpzf_literal(marker)) %}
  {% endfor %}
  {% set register %}
    insert into {{ mpzf.mpzf_relation('_mpzf_objects') }}
      (object_name, definition, owner_token, state, last_load_seq, checkpoint, row_timestamps_ready)
    values ({{ mpzf.mpzf_literal(name) }}, {{ mpzf.mpzf_literal(canonical) }}, {{ mpzf.mpzf_literal(marker) }},
      'Ready', 0, 0, true)
  {% endset %}
  {% do ddl.append(register) %}
  {% do mpzf.mpzf_transaction(ddl) %}
{%- endmacro %}

{% macro snowflake__mpzf_create_object(name, canonical, tables, definition) -%}
  {% set objects = mpzf.mpzf_relation('_mpzf_objects') %}
  {% set matching = mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) %}
  {% set same_definition = mpzf.mpzf_equal('definition', mpzf.mpzf_literal(canonical)) %}
  {% set existing = mpzf.mpzf_object_row(name, false) %}
  {% if existing is none %}
    {% set occupied = mpzf.mpzf_comments(tables.keys() | list) %}
    {% if occupied %}
      {# Another create can commit its registration before beginning DDL. #}
      {% set existing = mpzf.mpzf_object_row(name, false) %}
      {% if existing is none %}
        {{ mpzf.mpzf_error('unmanaged physical table: ' ~ (occupied.keys() | list | first)) }}
      {% endif %}
    {% endif %}
  {% endif %}
  {% set register %}
    insert into {{ objects }}
      (object_name, definition, owner_token, state, last_load_seq, checkpoint, row_timestamps_ready)
    select {{ mpzf.mpzf_literal(name) }}, {{ mpzf.mpzf_literal(canonical) }},
           'mpzf object v1 ' || uuid_string(), 'Creating', 0, 0, false
    where not exists (select 1 from {{ objects }} where {{ matching }})
  {% endset %}
  {% do mpzf.mpzf_transaction([mpzf.mpzf_guard(), mpzf.mpzf_guard_check(), register,
      mpzf.mpzf_assert('exists (select 1 from ' ~ objects ~ ' where ' ~ matching ~ ' and ' ~ same_definition ~ ')',
                  'incompatible definition for ' ~ name)]) %}
  {% set row = mpzf.mpzf_object_row(name) %}
  {% if row[2] == 'Creating' %}
    {% for identifier, body in tables.items() %}
      {% do run_query('create table if not exists ' ~ mpzf.mpzf_relation(identifier) ~ body
          ~ ' comment = ' ~ mpzf.mpzf_literal(row[1])) %}
    {% endfor %}
  {% endif %}
  {% do mpzf.mpzf_prepare_request_storage(name, definition, row[1]) %}
  {% do mpzf.mpzf_verify_primary_keys(tables, definition) %}
  {% set ready %}
    update {{ objects }} set state = 'Ready'
    where {{ matching }} and {{ same_definition }} and state = 'Creating'
  {% endset %}
  {% do mpzf.mpzf_transaction([mpzf.mpzf_guard(), mpzf.mpzf_guard_check(), ready]) %}
{%- endmacro %}
