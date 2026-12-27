{% macro native_quote(name) -%}
  "{{ name | replace('"', '""') }}"
{%- endmacro %}

{% macro native_literal(value) -%}
  {% set value = value | string %}
  {% if target.type == 'snowflake' %}{% set value = value | replace('\\', '\\\\') %}{% endif %}
  '{{ value | replace("'", "''") }}'
{%- endmacro %}

{% macro native_relation(name) -%}
  {{ native_quote(target.database) }}.{{ native_quote(target.schema) }}.{{ native_quote(name) }}
{%- endmacro %}

{% macro native_type(kind) -%}
  {{ {'int64': ('number(19,0)' if target.type == 'snowflake' else 'bigint'),
      'text': 'varchar', 'bool': 'boolean'}.get(kind, kind) }}
{%- endmacro %}

{% macro native_emit(value) -%}
  {% do log('MPZF_RESULT ' ~ tojson(value), info=true) %}
{%- endmacro %}

{% macro native_catalog_match(column, name) -%}
  {% if target.type == 'duckdb' -%}
    encode({{ column }}) = encode({{ native_literal(name) }})
  {%- else -%}
    {{ column }} = {{ native_literal(name) }}
  {%- endif %}
{%- endmacro %}

{% macro native_preflight() %}
  {% set catalog = 'information_schema' if target.type == 'duckdb'
    else native_quote(target.database) ~ '.information_schema' %}
  {% set diagnostic = 'The native acceptance target must be an empty test schema' %}
  {% set schema_query %}
    select count(*) from {{ catalog }}.schemata
    where {{ native_catalog_match('catalog_name', target.database) }}
      and {{ native_catalog_match('schema_name', target.schema) }}
  {% endset %}
  {% if run_query(schema_query).rows[0][0] != 1 %}
    {{ exceptions.raise_compiler_error(diagnostic ~ ' with exact database and schema names') }}
  {% endif %}
  {% set tables_query %}
    select count(*) from {{ catalog }}.tables
    where {{ native_catalog_match('table_catalog', target.database) }}
      and {{ native_catalog_match('table_schema', target.schema) }}
  {% endset %}
  {% if run_query(tables_query).rows[0][0] != 0 %}
    {{ exceptions.raise_compiler_error(diagnostic) }}
  {% endif %}
  {% do native_emit({'adapter': target.type, 'schema': target.schema}) %}
{% endmacro %}

{% macro native_stage(identifier, columns, records) %}
  {% set stage = native_relation(identifier) %}
  {% set ddl %}
    create or replace table {{ stage }} (
      "_mpzf_row" {{ native_type('int64') }},
      "_mpzf_op" {{ native_type('text') }},
      {% for col in columns %}
        {{ native_quote(col.name) }} {{ native_type(col.type) }}{{ ',' if not loop.last }}
      {% endfor %}
    )
  {% endset %}
  {% do run_query(ddl) %}
  {% if records %}
    {% set insert %}
      insert into {{ stage }} values
      {% for record in records %}
        ({{ record.row | int if record.row is not none else 'null' }},
         {{ native_literal(record.op) if record.op is not none else 'null' }},
         {% for col in columns %}
           {% set value = record.data.get(col.name) %}
           {% if value is none %}null
           {% elif col.type == 'bool' %}{{ 'true' if value else 'false' }}
           {% else %}{{ native_literal(value) }}{% endif %}
           {{ ',' if not loop.last }}
         {% endfor %}){{ ',' if not loop.last }}
      {% endfor %}
    {% endset %}
    {% do run_query(insert) %}
  {% endif %}
  {% do native_emit({'rows': records | length}) %}
{% endmacro %}

{% macro native_drop_stage(identifier) %}
  {% do run_query('drop table if exists ' ~ native_relation(identifier)) %}
  {% do native_emit({'dropped': true}) %}
{% endmacro %}

{% macro native_result_rows(query, columns, prefix_count) %}
  {% set rows = [] %}
  {% for row in run_query(query).rows %}
    {% set normalized = [] %}
    {% for value in row %}
      {% if loop.index0 >= prefix_count and columns[loop.index0 - prefix_count].type == 'int64' and value is not none %}
        {% do normalized.append(value | int) %}
      {% else %}
        {% do normalized.append(value) %}
      {% endif %}
    {% endfor %}
    {% do rows.append(normalized) %}
  {% endfor %}
  {{ return(rows) }}
{% endmacro %}

{% macro native_utc(field) -%}
  {% if target.type == 'snowflake' %}
    to_varchar(convert_timezone('UTC', {{ field }}), 'YYYY-MM-DD"T"HH24:MI:SS.FF6"Z"')
  {% else %}
    strftime({{ field }} at time zone 'UTC', '%Y-%m-%dT%H:%M:%S.%fZ')
  {% endif %}
{%- endmacro %}

{% macro native_inbound_stamps(name, seq) %}
  {% set query %}
    select {{ native_utc('"_mpzf_received_at"') }}
    from {{ native_relation(name ~ '__inbound') }}
    where "_mpzf_seq" = {{ seq | int }}
    order by "_mpzf_row"
  {% endset %}
  {% set stamps = [] %}
  {% for row in run_query(query).rows %}
    {% do stamps.append(row[0]) %}
  {% endfor %}
  {% set now = run_query('select ' ~ native_utc('current_timestamp')).rows[0][0] %}
  {% do native_emit({'stamps': stamps, 'now': now}) %}
{% endmacro %}

{% macro native_change_query(relation, select_data, stamped=false) -%}
  select "_mpzf_seq", "_mpzf_row", "_mpzf_part", "_mpzf_image",
    {% if stamped %}{{ native_utc('"_mpzf_activated_at"') }},{% endif %}
    {{ select_data }}
  from {{ relation }}
  order by "_mpzf_seq", "_mpzf_row", "_mpzf_part"
{%- endmacro %}

{% macro native_read_export(name, columns, after_seq=0, through_seq=none, frozen=false) %}
  {% set query %}
    select "_mpzf_record_type", "_mpzf_cursor", "_mpzf_seq", "_mpzf_row", "_mpzf_part",
      "_mpzf_image", {{ native_utc('"_mpzf_activated_at"') }}
      {% for col in columns %}
        , {% set identifier = native_quote(col.name) %}
        {% if col.type == 'int64' or col.type.startswith('decimal(') %}cast({{ identifier }} as varchar)
        {% else %}{{ identifier }}{% endif %}
      {% endfor %}
    {% if frozen %}
      from {{ ref(name ~ '__export_consumer') }}
    {% else %}
      from ({{ mpzf.mpzf_export_delta_sql(name, after_seq, through_seq) }}) export_rows
    {% endif %}
    order by case when "_mpzf_record_type" = 'change' then 0 else 1 end,
      "_mpzf_seq", "_mpzf_row", "_mpzf_part"
  {% endset %}
  {% do native_emit(native_result_rows(query, columns, 7)) %}
{% endmacro %}

{% macro native_request_parts(name, request_id) %}
  {% set query %}
    select part, sha256, input_rows, first_row from {{ native_relation('_mpzf_request_parts') }}
    where object_name = {{ native_literal(name) }} and request_id = {{ native_literal(request_id) }}
    order by part
  {% endset %}
  {% do native_emit(native_result_rows(query, [], 4)) %}
{% endmacro %}

{% macro native_read(name, columns, primary_key, generated=false) %}
  {% set relations = {} %}
  {% for kind in ['active', 'change_log', 'inbound'] %}
    {% set identifier = name ~ '__' ~ kind %}
    {% do relations.update({kind: ref(identifier ~ '_view') if generated else native_relation(identifier)}) %}
  {% endfor %}
  {% set select_data %}
    {% for col in columns %}
      {% set identifier = native_quote(col.name) %}
      {% if col.type == 'int64' or col.type.startswith('decimal(') %}cast({{ identifier }} as varchar)
      {% else %}{{ identifier }}{% endif %}{{ ',' if not loop.last }}
    {% endfor %}
  {% endset %}
  {% set active_query %}
    select {{ native_utc('"_mpzf_last_changed_at"') }}, {{ select_data }}
    from {{ relations.active }}
    order by {% for key in primary_key %}{{ native_quote(key) }}{{ ',' if not loop.last }}{% endfor %}
  {% endset %}
  {% set change_query = native_change_query(relations.change_log, select_data, generated) %}
  {% set inbound_query %}
    select "_mpzf_seq", "_mpzf_row", "_mpzf_request_id", "_mpzf_op",
      {{ native_utc('"_mpzf_received_at"') }}, {{ select_data }}
    from {{ relations.inbound }}
    order by "_mpzf_seq", "_mpzf_row"
  {% endset %}
  {% set snapshot = {} %}
  {% for kind, query, prefix_count in [('active', active_query, 1), ('images', change_query, 5 if generated else 4), ('inbound', inbound_query, 5)] %}
    {% do snapshot.update({kind: native_result_rows(query, columns, prefix_count)}) %}
  {% endfor %}
  {% if generated %}
    {% set consumer_query %}
      select {{ native_utc('"_mpzf_last_changed_at"') }}, {{ select_data }}
      from {{ ref(name ~ '__active_consumer') }}
      order by {% for key in primary_key %}{{ native_quote(key) }}{{ ',' if not loop.last }}{% endfor %}
    {% endset %}
    {% if native_result_rows(consumer_query, columns, 1) != snapshot.active %}
      {{ exceptions.raise_compiler_error('The active model consumer differs from its referenced view') }}
    {% endif %}
    {% set delta_query = native_change_query(ref(name ~ '__delta_consumer'), select_data, true) %}
    {% if native_result_rows(delta_query, columns, 5) != snapshot.images %}
      {{ exceptions.raise_compiler_error('The unbounded delta model differs from committed history') }}
    {% endif %}
  {% endif %}
  {% do native_emit(snapshot) %}
{% endmacro %}

{% macro native_restore_fault(fault, restore=false) %}
  {# Model an inconsistent restore on a separate object with two empty deliveries. #}
  {% set inbound = native_relation('restored__inbound') %}
  {% set journal = native_relation('restored__change_log') %}
  {% if fault in ['inbound', 'foreign'] %}
    {% if restore %}
      {% do run_query('delete from ' ~ inbound ~ ' where "_mpzf_seq" = 1') %}
    {% else %}
      {% do run_query('insert into ' ~ inbound ~
          " (_mpzf_seq, _mpzf_row, _mpzf_op, _mpzf_request_id, order_id, line_no, amount)
          values (1, 1, 'upsert', " ~ native_literal('r1' if fault == 'inbound' else 'other') ~ ", 'A', 1, 5.25)") %}
    {% endif %}
  {% elif fault == 'counter' %}
    {% do run_query('update ' ~ native_relation('_mpzf_objects') ~ ' set last_load_seq = '
        ~ (2 if restore else 1) ~ " where object_name = 'restored'") %}
  {% elif fault in ['cancelled', 'loaded'] %}
    {% set seq = 1 if fault == 'cancelled' else 2 %}
    {% if restore %}
      {% do run_query('delete from ' ~ journal ~ ' where "_mpzf_seq" = ' ~ seq) %}
    {% else %}
      {% do run_query('insert into ' ~ journal ~
          " (_mpzf_seq, _mpzf_row, _mpzf_part, _mpzf_image, order_id, line_no, amount)
          values (" ~ seq ~ ", 1, 0, 'new', 'A', 1, 5.25)") %}
    {% endif %}
  {% else %}
    {{ exceptions.raise_compiler_error('Unknown test restore fault') }}
  {% endif %}
{% endmacro %}

{% macro native_storage_fault(fault, restore=false) %}
  {# Used only in the disposable local project. Column changes run on empty tables. #}
  {% set inbound = native_relation('order_lines__inbound') %}
  {% if fault in ['inbound', 'active', 'change_log'] %}
    {% do run_query('alter table ' ~ native_relation('order_lines__' ~ fault)
        ~ ' alter column amount type decimal(12,' ~ (2 if restore else 1) ~ ')') %}
  {% elif fault == 'timestamp' %}
    {% do run_query('alter table ' ~ inbound ~
        (' add column "_mpzf_received_at" timestamptz' if restore else ' drop column "_mpzf_received_at"')) %}
  {% elif fault == 'owner' %}
    {% set marker = run_query("select owner_token from " ~ native_relation('_mpzf_objects')
        ~ " where object_name = 'order_lines'").rows[0][0] if restore else 'other' %}
    {% do run_query('comment on table ' ~ inbound ~ ' is ' ~ native_literal(marker)) %}
  {% else %}
    {{ exceptions.raise_compiler_error('Unknown test storage fault') }}
  {% endif %}
{% endmacro %}

{% macro native_finish_fault(enabled) %}
  {# Row 4 still carries its non-key values, so it cannot be a delete. #}
  {% set query %}
    update {{ native_relation('line_notes__inbound') }}
    set "_mpzf_op" = {{ native_literal('delete' if enabled else 'upsert') }}
    where "_mpzf_seq" = 1 and "_mpzf_row" = 4
  {% endset %}
  {% do run_query(query) %}
{% endmacro %}

{% macro native_queue_fault(fault, restore=false) %}
  {# Preserve the original timestamp and values for a retry on another connection. #}
  {% set inbound = native_relation('order_lines__inbound') %}
  {% set backup = native_relation('native_saved_correction') %}
  {% set changes = {
    'missing': 'delete from ' ~ inbound,
    'ordinal': 'update ' ~ inbound ~ ' set "_mpzf_row" = 3',
    'id': 'update ' ~ inbound ~ " set _mpzf_request_id = 'r2 '",
    'operation': 'update ' ~ inbound ~ " set _mpzf_op = 'replace'",
    'delete_payload': 'update ' ~ inbound ~ " set _mpzf_op = 'delete'",
    'required': 'update ' ~ inbound ~ ' set amount = null'
  } %}
  {% if restore %}
    {% do run_query('delete from ' ~ inbound ~ ' where "_mpzf_seq" = 2') %}
    {% do run_query('insert into ' ~ inbound ~ ' select * from ' ~ backup) %}
    {% do run_query('drop table ' ~ backup) %}
  {% else %}
    {% do run_query('create table ' ~ backup ~ ' as select * from ' ~ inbound ~ ' where "_mpzf_seq" = 2') %}
    {% do run_query(changes[fault] ~ ' where "_mpzf_seq" = 2 and "_mpzf_row" = 2') %}
  {% endif %}
{% endmacro %}

{% macro native_activation_fault(enabled) %}
  {% set index = 'native_acceptance_injected_failure' %}
  {% if enabled %}
    {% set query %}
      create unique index {{ index }} on {{ native_relation('order_lines__active') }}
      ((case when "amount" = 125.00 then 2 else "line_no" end))
    {% endset %}
  {% else %}
    {% set query %}drop index {{ native_relation(index) }}{% endset %}
  {% endif %}
  {% do run_query(query) %}
  {% do native_emit({'fault_enabled': enabled}) %}
{% endmacro %}

{% macro native_cancel_fault(enabled) %}
  {% set index = 'native_acceptance_cancel_failure' %}
  {% if enabled %}
    {% set query %}
      create unique index {{ index }} on {{ native_relation('_mpzf_requests') }}
      (object_name, (case when state = 'Cancelled' then 1 else seq end))
    {% endset %}
  {% else %}
    {% set query %}drop index {{ native_relation(index) }}{% endset %}
  {% endif %}
  {% do run_query(query) %}
{% endmacro %}

{% macro native_primary_key() %}
  {% set query %}
    select cast(to_json(constraint_column_names) as varchar) from duckdb_constraints()
    where database_name = {{ native_literal(target.database) }}
      and schema_name = {{ native_literal(target.schema) }}
      and table_name = 'order_lines__active' and constraint_type = 'PRIMARY KEY'
  {% endset %}
  {% do native_emit(fromjson(run_query(query).rows[0][0])) %}
{% endmacro %}

{% macro native_seed_v1(digest1, digest2) %}
  {# This isolated DuckDB database models v1 without running any current writer. #}
  {% set metadata = 'mpzf metadata v1' %}
  {% set owner = 'mpzf object v1 acceptance-fixture' %}
  {% set catalog = '{"columns": [{"name": "order_id", "nullable": false, "type": "text"}, {"name": "line_no", "nullable": false, "type": "int64"}, {"name": "amount", "nullable": false, "type": "decimal(12,2)"}], "name": "order_lines", "primary_key": ["order_id", "line_no"]}' %}
  {% set guard = native_relation('_mpzf_guard') %}
  {% set objects = native_relation('_mpzf_objects') %}
  {% set requests = native_relation('_mpzf_requests') %}
  {% set inbound = native_relation('order_lines__inbound') %}
  {% set active = native_relation('order_lines__active') %}
  {% set change_log = native_relation('order_lines__change_log') %}
  {% set fixture %}
    create table {{ guard }} as select cast(0 as bigint) as epoch;
    create table {{ objects }} (
      object_name varchar primary key not null, definition varchar not null,
      owner_token varchar not null, state varchar not null,
      last_load_seq bigint not null, checkpoint bigint not null
    );
    create table {{ requests }} (
      object_name varchar not null, request_id varchar not null, seq bigint not null,
      sha256 varchar not null, input_rows bigint not null, state varchar not null,
      inserted_keys bigint, updated_keys bigint, deleted_keys bigint, image_count bigint,
      primary key (object_name, request_id), unique (object_name, seq)
    );
    create table {{ inbound }} (
      "_mpzf_seq" bigint not null, "_mpzf_row" bigint not null, "_mpzf_op" varchar not null,
      "order_id" varchar not null, "line_no" bigint not null, "amount" decimal(12, 2),
      primary key ("_mpzf_seq", "_mpzf_row")
    );
    create table {{ active }} (
      "order_id" varchar not null, "line_no" bigint not null, "amount" decimal(12, 2) not null,
      primary key ("order_id", "line_no")
    );
    create table {{ change_log }} (
      "_mpzf_seq" bigint not null, "_mpzf_row" bigint not null, "_mpzf_part" bigint not null,
      "_mpzf_image" varchar not null, "order_id" varchar not null, "line_no" bigint not null,
      "amount" decimal(12, 2) not null, primary key ("_mpzf_seq", "_mpzf_row", "_mpzf_part")
    );
    {% for relation in [guard, objects, requests] %}
      comment on table {{ relation }} is {{ native_literal(metadata) }};
    {% endfor %}
    {% for relation in [inbound, active, change_log] %}
      comment on table {{ relation }} is {{ native_literal(owner) }};
    {% endfor %}
    insert into {{ objects }} values ('order_lines', {{ native_literal(catalog) }}, {{ native_literal(owner) }}, 'Ready', 2, 1);
    insert into {{ requests }} values
      ('order_lines', 'r1', 1, {{ native_literal(digest1) }}, 2, 'Activated', 2, 0, 0, 2),
      ('order_lines', 'r2', 2, {{ native_literal(digest2) }}, 2, 'Loaded', null, null, null, null);
    insert into {{ inbound }} values (2, 1, 'upsert', 'A', 1, 115.00), (2, 2, 'upsert', 'A', 1, 125.00);
    insert into {{ active }} values ('A', 1, 100.00), ('A', 2, 9.00);
    insert into {{ change_log }} values (1, 1, 0, 'new', 'A', 1, 100.00), (1, 2, 0, 'new', 'A', 2, 9.00);
    select 1
  {% endset %}
  {% do run_query(fixture) %}
{% endmacro %}

{% macro native_seed_v02(digests, recorded, open_part_digest) %}
  {# Extend the v1 seed using only the schema and receipts recorded by v0.2. #}
  {% do native_seed_v1(digests[0], digests[1]) %}
  {% set objects = native_relation('_mpzf_objects') %}
  {% set requests = native_relation('_mpzf_requests') %}
  {% set parts = native_relation('_mpzf_request_parts') %}
  {% set inbound = native_relation('order_lines__inbound') %}
  {% set active = native_relation('order_lines__active') %}
  {% set change_log = native_relation('order_lines__change_log') %}
  {% set migration_fixture %}
    alter table {{ requests }} alter column sha256 drop not null;
    alter table {{ requests }} add column started_at timestamptz;
    alter table {{ requests }} add column loaded_at timestamptz;
    alter table {{ requests }} add column activated_at timestamptz;
    create table {{ parts }} (
      object_name varchar not null, request_id varchar not null, part bigint not null,
      sha256 varchar not null, input_rows bigint not null, first_row bigint,
      primary key (object_name, request_id, part)
    );
    comment on table {{ parts }} is 'mpzf metadata v1';
    alter table {{ inbound }} add column "_mpzf_request_id" varchar;
    delete from {{ inbound }};
    alter table {{ inbound }} alter column "_mpzf_request_id" set not null;
    update {{ objects }} set last_load_seq = 5, checkpoint = 2;
    update {{ requests }} set started_at = {{ native_literal(recorded.initial) }},
      loaded_at = {{ native_literal(recorded.initial) }},
      activated_at = {{ native_literal(recorded.initial_activation) }}
      where seq = 1;
    update {{ requests }} set state = 'Activated', inserted_keys = 0, updated_keys = 1,
      deleted_keys = 0, image_count = 2 where seq = 2;
    insert into {{ requests }} values
      ('order_lines', 'r3', 3, {{ native_literal(digests[2]) }}, 2, 'Loaded',
       null, null, null, null,
       {{ native_literal(recorded.queued) }}, {{ native_literal(recorded.queued) }}, null),
      ('order_lines', 'r4', 4, null, 1, 'Loaded', null, null, null, null,
       {{ native_literal(recorded.queued) }}, {{ native_literal(recorded.multipart_finish) }}, null),
      ('order_lines', 'r5', 5, null, 4, 'Writing', null, null, null, null,
       {{ native_literal(recorded.multipart_finish) }}, null, null);
    insert into {{ parts }} values
      ('order_lines', 'r4', 1, {{ native_literal(digests[3]) }}, 1, 1),
      ('order_lines', 'r4', 2, {{ native_literal(digests[4]) }}, 0, null),
      ('order_lines', 'r5', 1, {{ native_literal(open_part_digest) }}, 4, 1);
    insert into {{ inbound }} values
      (3, 1, 'delete', 'A', 2, null, 'r3'),
      (3, 2, 'delete', 'absent', 99, null, 'r3'),
      (4, 1, 'upsert', 'A', 1, 125.00, 'r4'),
      (5, 1, 'upsert', 'B', 1, 5.00, 'r5'),
      (5, 2, 'delete', 'A', 1, null, 'r5'),
      (5, 3, 'upsert', 'A', 1, -0.01, 'r5'),
      (5, 4, 'delete', 'B', 1, null, 'r5');
    update {{ active }} set "amount" = 125.00 where "order_id" = 'A' and "line_no" = 1;
    insert into {{ change_log }} values
      (2, 2, 0, 'before', 'A', 1, 100.00),
      (2, 2, 1, 'after', 'A', 1, 125.00);
    select 1
  {% endset %}
  {% do run_query(migration_fixture) %}
{% endmacro %}

{% macro native_schema_columns() %}
  {% set query %}
    select table_name, column_name, data_type, is_nullable
    from {% if target.type == 'snowflake' %}{{ native_quote(target.database) }}.{% endif %}information_schema.columns
    where table_catalog = {{ native_literal(target.database) }}
      and table_schema = {{ native_literal(target.schema) }}
    order by table_name, ordinal_position
  {% endset %}
  {% set columns = [] %}
  {% for row in run_query(query).rows %}
    {% do columns.append(row | list) %}
  {% endfor %}
  {% do native_emit(columns) %}
{% endmacro %}

{% macro native_v1_sql_delta() %}
  {% set delta = mpzf.mpzf_delta_sql('order_lines') %}
  {% set query %}
    select "_mpzf_seq", "_mpzf_row", "_mpzf_part", "_mpzf_image",
      "order_id", "line_no", cast("amount" as varchar), {{ native_utc('"_mpzf_activated_at"') }}
    from ({{ delta }}) as history
    order by "_mpzf_seq", "_mpzf_row", "_mpzf_part"
  {% endset %}
  {% set last_column = run_query('describe ' ~ delta).rows[-1] %}
  {% set images = [] %}
  {% for row in run_query(query).rows %}
    {% do images.append(row | list) %}
  {% endfor %}
  {% set epoch = run_query('select epoch from ' ~ native_relation('_mpzf_guard')).rows[0][0] %}
  {% do native_emit({'images': images, 'column': last_column[0], 'type': last_column[1], 'epoch': epoch}) %}
{% endmacro %}

{% macro native_append_fault(enabled) %}
  {# Fail the part receipt insert after the new rows have reached inbound. #}
  {% set index = 'native_acceptance_append_failure' %}
  {% if enabled %}
    {% set query %}
      create unique index {{ index }} on {{ native_relation('_mpzf_request_parts') }}
      (object_name, request_id, (case when part = 3 then 1 else part end))
    {% endset %}
  {% else %}
    {% set query %}drop index {{ native_relation(index) }}{% endset %}
  {% endif %}
  {% do run_query(query) %}
{% endmacro %}

{% macro native_last_sequence() %}
  {# Only used at the end of the disposable local DuckDB run. #}
  {% do run_query("update " ~ native_relation('_mpzf_objects')
      ~ " set last_load_seq = 9223372036854775806 where object_name = 'order_lines'") %}
{% endmacro %}
