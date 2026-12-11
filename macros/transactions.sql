{% macro mpzf_transaction(statements) -%}
  {% do adapter.dispatch('mpzf_transaction', 'mpzf')(statements) %}
{%- endmacro %}

{% macro duckdb__mpzf_transaction(statements) -%}
  {% do run_query('begin transaction;\n' ~ statements | join(';\n') ~ ';\ncommit;\nselect 1') %}
{%- endmacro %}

{% macro snowflake__mpzf_transaction(statements) -%}
  {% set block %}
    declare
      mpzf_failure varchar;
    begin
      begin transaction;
      {{ statements | join(';\n') }};
      commit;
      return 'committed';
    exception
      when other then
        rollback;
        raise;
    end;
  {% endset %}
  {% set result = run_query('execute immediate ' ~ mpzf.mpzf_literal(block)).rows %}
  {% if result | length != 1 or result[0][0] != 'committed' %}
    {{ exceptions.raise_compiler_error(result[0][0] if result | length == 1
        else 'MPZF_BACKEND missing Snowflake transaction outcome') }}
  {% endif %}
{%- endmacro %}

{% macro mpzf_assert(condition, message, category='INPUT', expression=false) -%}
  {% set diagnostic = message if expression else mpzf.mpzf_literal('MPZF_' ~ category ~ ' ' ~ message) %}
  {{ adapter.dispatch('mpzf_assert', 'mpzf')(condition, diagnostic) }}
{%- endmacro %}

{% macro duckdb__mpzf_assert(condition, diagnostic) -%}
  select case when ({{ condition }}) then 1 else error({{ diagnostic }}) end
{%- endmacro %}

{% macro snowflake__mpzf_assert(condition, diagnostic) -%}
  if (not coalesce(({{ condition }}), false)) then
    select message into :mpzf_failure from (select {{ diagnostic }} as message) mpzf_diagnostic;
    rollback;
    return mpzf_failure;
  end if
{%- endmacro %}

{% macro mpzf_guard() -%}
  update {{ mpzf.mpzf_relation('_mpzf_guard') }} set epoch = epoch + 1
{%- endmacro %}

{% macro mpzf_guard_check() -%}
  {{ mpzf.mpzf_assert('(select count(*) = 1 and min(epoch) > 0 from ' ~ mpzf.mpzf_relation('_mpzf_guard') ~ ')',
      'invalid warehouse writer guard', 'BACKEND') }}
{%- endmacro %}

{% macro mpzf_comments(names) -%}
  {% set sql = adapter.dispatch('mpzf_comments', 'mpzf')(names) %}
  {% set result = {} %}
  {% for row in run_query(sql).rows %}
    {% do result.update({row[0]: row[1]}) %}
  {% endfor %}
  {{ return(result) }}
{%- endmacro %}

{% macro duckdb__mpzf_comments(names) -%}
  select table_name, comment from duckdb_tables()
  where database_name = {{ mpzf.mpzf_literal(target.database) }}
    and schema_name = {{ mpzf.mpzf_literal(target.schema) }}
    and table_name in ({% for name in names %}{{ mpzf.mpzf_literal(name) }}{% if not loop.last %}, {% endif %}{% endfor %})
{%- endmacro %}

{% macro snowflake__mpzf_comments(names) -%}
  select table_name, comment from {{ mpzf.mpzf_q(target.database) }}.information_schema.tables
  where {{ mpzf.mpzf_equal('table_schema', mpzf.mpzf_literal(target.schema)) }}
    and table_type = 'BASE TABLE'
    and table_name collate 'utf8' in ({% for name in names %}{{ mpzf.mpzf_literal(name) }}{% if not loop.last %}, {% endif %}{% endfor %})
{%- endmacro %}

{% macro mpzf_bootstrap() -%}
  {% set objects = mpzf.mpzf_relation('_mpzf_objects') %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set guard = mpzf.mpzf_relation('_mpzf_guard') %}
  {% set parts = mpzf.mpzf_relation('_mpzf_request_parts') %}
  {% set number = mpzf.mpzf_type('int64') %}
  {% set string = mpzf.mpzf_type('text') %}
  {% set marker = 'mpzf metadata v1' %}
  {% set names = ['_mpzf_guard', '_mpzf_objects', '_mpzf_requests', '_mpzf_request_parts'] %}
  {% set comments = mpzf.mpzf_comments(names) %}
  {% for name, comment in comments.items() %}
    {% if comment != marker %}
      {{ exceptions.raise_compiler_error('MPZF_BACKEND unmanaged metadata table: ' ~ name) }}
    {% endif %}
  {% endfor %}
  {% set guard_body = 'as select cast(0 as ' ~ number ~ ') as epoch' %}
  {% set objects_body %}
    (object_name {{ string }} primary key not null,
     definition {{ string }} not null,
     owner_token {{ string }} not null,
     state {{ string }} not null,
     last_load_seq {{ number }} not null,
     checkpoint {{ number }} not null,
     row_timestamps_ready boolean)
  {% endset %}
  {% set requests_body %}
    (object_name {{ string }} not null,
     request_id {{ string }} not null,
     seq {{ number }} not null,
     sha256 {{ string }},
     input_rows {{ number }} not null,
     state {{ string }} not null,
     inserted_keys {{ number }},
     updated_keys {{ number }},
     deleted_keys {{ number }},
     image_count {{ number }},
     started_at {{ mpzf.mpzf_request_time_type() }},
     loaded_at {{ mpzf.mpzf_request_time_type() }},
     activated_at {{ mpzf.mpzf_request_time_type() }},
     cancelled_at {{ mpzf.mpzf_request_time_type() }},
     cancel_reason {{ string }},
     primary key (object_name, request_id),
     unique (object_name, seq))
  {% endset %}
  {% set parts_body = mpzf.mpzf_request_parts_body() %}
  {% if target.type == 'duckdb' %}
    {% if comments | length == names | length or (comments | length == 3 and '_mpzf_request_parts' not in comments) %}
      {% do mpzf.mpzf_upgrade_requests(comments) %}
      {{ return(none) }}
    {% elif comments %}
      {{ exceptions.raise_compiler_error('MPZF_BACKEND partial DuckDB metadata schema') }}
    {% endif %}
    {% set ddl = [
      'create table ' ~ guard ~ ' ' ~ guard_body,
      'create table ' ~ objects ~ objects_body,
      'create table ' ~ requests ~ requests_body,
      'create table ' ~ parts ~ parts_body
    ] %}
    {% for name in names %}
      {% do ddl.append('comment on table ' ~ mpzf.mpzf_relation(name) ~ ' is ' ~ mpzf.mpzf_literal(marker)) %}
    {% endfor %}
    {% do mpzf.mpzf_transaction(ddl) %}
  {% else %}
    {% if comments | length != names | length %}
      {% do run_query('create table if not exists ' ~ guard ~ ' comment = ' ~ mpzf.mpzf_literal(marker) ~ ' ' ~ guard_body) %}
      {% do run_query('create table if not exists ' ~ objects ~ objects_body ~ ' comment = ' ~ mpzf.mpzf_literal(marker)) %}
      {% do run_query('create table if not exists ' ~ requests ~ requests_body ~ ' comment = ' ~ mpzf.mpzf_literal(marker)) %}
      {% do run_query('create table if not exists ' ~ parts ~ parts_body ~ ' comment = ' ~ mpzf.mpzf_literal(marker)) %}
      {% set comments = mpzf.mpzf_comments(names) %}
      {% for name in names %}
        {% if comments.get(name) != marker %}
          {{ exceptions.raise_compiler_error('MPZF_BACKEND unmanaged or missing metadata table: ' ~ name) }}
        {% endif %}
      {% endfor %}
    {% endif %}
    {% do mpzf.mpzf_upgrade_requests(comments) %}
  {% endif %}
{%- endmacro %}

{% macro mpzf_request_time_type() -%}
  {{ return('timestamp_tz' if target.type == 'snowflake' else 'timestamptz') }}
{%- endmacro %}

{% macro mpzf_event_time() -%}
  {{ return(mpzf.mpzf_utc_time('current_timestamp(6)') if target.type == 'snowflake' else 'current_timestamp') }}
{%- endmacro %}

{% macro mpzf_utc_time(expression) -%}
  {{ return("convert_timezone('UTC', " ~ expression ~ ")" if target.type == 'snowflake' else expression) }}
{%- endmacro %}

{% macro mpzf_request_parts_body() -%}
  {% set number = mpzf.mpzf_type('int64') %}
  {% set string = mpzf.mpzf_type('text') %}
  (object_name {{ string }} not null,
   request_id {{ string }} not null,
   part {{ number }} not null,
   sha256 {{ string }} not null,
   input_rows {{ number }} not null,
   first_row {{ number }},
   primary key (object_name, request_id, part))
{%- endmacro %}

{% macro mpzf_upgrade_requests(comments) -%}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set parts = mpzf.mpzf_relation('_mpzf_request_parts') %}
  {% set cols = mpzf.mpzf_request_columns() %}
  {% set ddl = [] %}
  {% set marker = mpzf.mpzf_row_timestamp_marker() %}
  {% if marker is none %}
    {% do ddl.append('alter table ' ~ mpzf.mpzf_relation('_mpzf_objects')
      ~ ' add column if not exists row_timestamps_ready boolean') %}
  {% endif %}
  {% set time_type = mpzf.mpzf_request_time_type() %}
  {% for name in ['started_at', 'loaded_at', 'activated_at', 'cancelled_at'] %}
    {% if name not in cols %}
      {% do ddl.append('alter table ' ~ requests ~ ' add column if not exists ' ~ name ~ ' ' ~ time_type) %}
    {% elif not mpzf.mpzf_matches_type(cols[name], 'timestamp_tz') or cols[name][4] != 'YES' %}
      {{ exceptions.raise_compiler_error('MPZF_BACKEND incompatible request timestamp column: ' ~ name) }}
    {% endif %}
  {% endfor %}
  {% if 'cancel_reason' not in cols %}
    {% do ddl.append('alter table ' ~ requests ~ ' add column if not exists cancel_reason ' ~ mpzf.mpzf_type('text')) %}
  {% elif not mpzf.mpzf_matches_type(cols['cancel_reason'], 'text') or cols['cancel_reason'][4] != 'YES' %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND incompatible request cancellation reason column') }}
  {% endif %}
  {% if 'sha256' not in cols or not mpzf.mpzf_matches_type(cols['sha256'], 'text') %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND incompatible request checksum column') }}
  {% elif cols['sha256'][4] == 'NO' %}
    {% do ddl.append('alter table ' ~ requests ~ ' alter column sha256 drop not null') %}
  {% endif %}
  {% if '_mpzf_request_parts' not in comments %}
    {% do ddl.append('create table ' ~ parts ~ ' ' ~ mpzf.mpzf_request_parts_body()) %}
    {% do ddl.append('comment on table ' ~ parts ~ " is 'mpzf metadata v1'") %}
  {% endif %}
  {% if ddl and target.type == 'duckdb' %}
    {% do mpzf.mpzf_transaction([mpzf.mpzf_guard(), mpzf.mpzf_guard_check()] + ddl) %}
  {% else %}
    {% for statement in ddl %}
      {% do run_query(statement) %}
    {% endfor %}
  {% endif %}
{%- endmacro %}
