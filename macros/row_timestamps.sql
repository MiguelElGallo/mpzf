{% macro mpzf_row_timestamp_marker(columns=none) -%}
  {% if columns is none %}
    {% set columns = mpzf.mpzf_column_info(target.database, target.schema, '_mpzf_objects') %}
  {% endif %}
  {% for column in columns %}
    {% if column[0] | lower == 'row_timestamps_ready' %}
      {% if not mpzf.mpzf_matches_type(column, 'bool') %}
        {{ exceptions.raise_compiler_error('MPZF_BACKEND incompatible row timestamp storage marker') }}
      {% endif %}
      {{ return(column) }}
    {% endif %}
  {% endfor %}
  {{ return(none) }}
{%- endmacro %}

{% macro mpzf_prepare_request_storage(name, definition, owner_token) -%}
  {% set inbound_name = name ~ '__inbound' %}
  {% set active_name = name ~ '__active' %}
  {% set changes_name = name ~ '__change_log' %}
  {% set names = [inbound_name, active_name, changes_name] %}
  {% do mpzf.mpzf_verify_ownership(names, owner_token) %}
  {% set layouts = mpzf.mpzf_columns_by_table(target.database, target.schema, names + ['_mpzf_objects']) %}
  {% set objects = mpzf.mpzf_relation('_mpzf_objects') %}
  {% set object_filter = mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) %}
  {% set owner_filter = mpzf.mpzf_equal('owner_token', mpzf.mpzf_literal(owner_token)) %}
  {% if mpzf.mpzf_row_timestamp_marker(layouts['_mpzf_objects']) is not none %}
    {% set ready_sql %}
      select row_timestamps_ready from {{ objects }} where {{ object_filter }} and {{ owner_filter }}
    {% endset %}
    {% set ready = run_query(ready_sql).rows %}
    {% if ready | length == 1 and ready[0][0] %}
      {# A missing column on already upgraded storage is drift, not a legacy migration. #}
      {% do mpzf.mpzf_verify_columns(names, definition, layouts) %}
      {{ return(none) }}
    {% endif %}
  {% endif %}

  {% set pending = 'not coalesce(row_timestamps_ready, false)' %}
  {% set stamps = {inbound_name: '_mpzf_received_at', active_name: '_mpzf_last_changed_at'} %}
  {% set request_column = namespace(info=none) %}
  {% set ddl = [] %}
  {% for identifier, stamp in stamps.items() %}
    {% set columns = {} %}
    {% for column in layouts[identifier] %}
      {% do columns.update({column[0]: column}) %}
    {% endfor %}
    {% if identifier == inbound_name %}
      {% set request_column.info = columns.get('_mpzf_request_id') %}
    {% endif %}
    {% set existing = columns.get(stamp) %}
    {% if existing is none %}
      {% do ddl.append('alter table ' ~ mpzf.mpzf_relation(identifier) ~ ' add column if not exists '
        ~ mpzf.mpzf_q(stamp) ~ ' ' ~ mpzf.mpzf_request_time_type()) %}
    {% elif not mpzf.mpzf_matches_type(existing, 'timestamp_tz') or existing[4] != 'YES' %}
      {{ exceptions.raise_compiler_error('MPZF_BACKEND incompatible physical column ' ~ identifier ~ '.' ~ stamp) }}
    {% endif %}
  {% endfor %}

  {% do mpzf.mpzf_bootstrap() %}
  {% do mpzf.mpzf_prepare_inbound_request_ids(name, inbound_name, request_column.info) %}

  {% set inbound = mpzf.mpzf_relation(inbound_name) %}
  {% set active = mpzf.mpzf_relation(active_name) %}
  {% set changes = mpzf.mpzf_relation(changes_name) %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set receipt_filter = mpzf.mpzf_equal('r.object_name', mpzf.mpzf_literal(name)) %}
  {% set still_pending %}
    exists (select 1 from {{ objects }} where {{ object_filter }} and {{ owner_filter }} and {{ pending }})
  {% endset %}
  {% set backfill_inbound %}
    update {{ inbound }} set "_mpzf_received_at" = {{ mpzf.mpzf_utc_time('r.loaded_at') }}
    from {{ requests }} r
    where {{ receipt_filter }} and "_mpzf_seq" = r.seq and r.sha256 is not null
      and r.loaded_at is not null and "_mpzf_received_at" is null and {{ still_pending }}
  {% endset %}
  {% set backfill_active %}
    update {{ active }} set "_mpzf_last_changed_at" = {{ mpzf.mpzf_utc_time('r.activated_at') }}
    from (
      select {% for key in definition.primary_key %}c.{{ mpzf.mpzf_q(key) }}, {% endfor %}
        c."_mpzf_seq", row_number() over (
          partition by {% for key in definition.primary_key %}
            {% set column = definition.columns | selectattr('name', 'equalto', key) | first %}
            {{ mpzf.mpzf_key_expression(column, 'c') }}{% if not loop.last %}, {% endif %}
          {% endfor %}
          order by c."_mpzf_seq" desc
        ) as "_mpzf_rank"
      from {{ changes }} c
      where c."_mpzf_image" in ('new', 'after')
    ) latest join {{ requests }} r on r.seq = latest."_mpzf_seq" and {{ receipt_filter }}
    where latest."_mpzf_rank" = 1 and r.activated_at is not null and "_mpzf_last_changed_at" is null
      and {{ mpzf.mpzf_key_join(definition, mpzf.mpzf_q(active_name), 'latest') }} and {{ still_pending }}
  {% endset %}
  {% set finish %}
    update {{ objects }} set row_timestamps_ready = true
    where {{ object_filter }} and {{ owner_filter }} and {{ pending }}
  {% endset %}
  {# On Snowflake, DDL commits independently. Record completion with the updates
     so a retry after any interruption can resume without changing known times. #}
  {% if target.type == 'snowflake' %}
    {% for statement in ddl %}
      {% do run_query(statement) %}
    {% endfor %}
    {% set ddl = [] %}
  {% endif %}
  {% do mpzf.mpzf_transaction([mpzf.mpzf_guard(), mpzf.mpzf_guard_check()] + ddl
      + [backfill_inbound, backfill_active, finish]) %}
  {% do mpzf.mpzf_verify_columns(names, definition,
      mpzf.mpzf_columns_by_table(target.database, target.schema, names)) %}
{%- endmacro %}
