{% macro mpzf_active_relation(name) -%}
  {% do mpzf.mpzf_identifier(name, 'object name') %}
  {{ mpzf.mpzf_relation(name ~ '__active') }}
{%- endmacro %}

{% macro mpzf_delta_bounds(name, after, through, checkpoint) -%}
  {% do mpzf.mpzf_identifier(name, 'object name') %}
  {% set lower = mpzf.mpzf_cursor(name, after, 0) %}
  {% set upper = mpzf.mpzf_cursor(name, through, checkpoint) %}
  {% if upper is not none and upper < lower %}
    {{ mpzf.mpzf_error('reversed cursor bounds for ' ~ name) }}
  {% endif %}
  {% if checkpoint is not none and (lower > checkpoint or upper > checkpoint) %}
    {{ mpzf.mpzf_error('cursor exceeds the committed checkpoint for ' ~ name ~ '@' ~ checkpoint) }}
  {% endif %}
  {{ return([lower, upper]) }}
{%- endmacro %}

{% macro mpzf_change_log_sql(name, change_log, requests) -%}
  select c.*, {{ mpzf.mpzf_utc_time('r.activated_at') }} as "_mpzf_activated_at"
  from {{ change_log }} c
  left join {{ requests }} r
    on r.seq = c."_mpzf_seq"
    and {{ mpzf.mpzf_equal('r.object_name', mpzf.mpzf_literal(name)) }}
{%- endmacro %}

{% macro mpzf_delta_sql(name, after_seq=0, through_seq=none) -%}
  {{ mpzf.mpzf_bounded_delta_sql(name, after_seq, through_seq, true) }}
{%- endmacro %}

{% macro mpzf_export_delta_sql(name, after_seq=0, through_seq=none) -%}
  {% if after_seq is boolean or through_seq is boolean %}
    {{ mpzf.mpzf_error('invalid cursor') }}
  {% endif %}
  {% set checkpoint = none %}
  {% if execute %}
    {% do mpzf.mpzf_require_target_schema() %}
    {% set object_row = mpzf.mpzf_require_ready(name) %}
    {% set checkpoint = object_row[4] | int %}
  {% endif %}
  {% set bounds = mpzf.mpzf_delta_bounds(name, after_seq, through_seq, checkpoint) %}
  {# Parsing has no committed checkpoint. Use an empty interval if no upper bound was supplied. #}
  {% set upper = bounds[1] if bounds[1] is not none else bounds[0] %}
  with mpzf_changes as (
    {{ mpzf.mpzf_bounded_delta_sql(name, bounds[0], upper, true) }}
  ), mpzf_export as (
    select 'change' as "_mpzf_record_type", cast(null as varchar) as "_mpzf_cursor", c.*
    from mpzf_changes c
    union all
    select 'checkpoint', {{ mpzf.mpzf_literal(name ~ '@' ~ upper) }}, c.*
    from (select 1) footer
    left join mpzf_changes c on false
  )
  select * from mpzf_export
  order by case when "_mpzf_record_type" = 'change' then 0 else 1 end,
    "_mpzf_seq", "_mpzf_row", "_mpzf_part"
{%- endmacro %}

{% macro mpzf_bounded_delta_sql(name, after_seq, through_seq, include_activation_time=false) -%}
  {% do mpzf.mpzf_identifier(name, 'object name') %}
  {% set bounds = mpzf.mpzf_delta_bounds(name, after_seq, through_seq, none) %}
  {% set change_log = mpzf.mpzf_relation(name ~ '__change_log') %}
  {% set receipts = namespace(has_activation_time=not execute) %}
  {% if include_activation_time and execute %}
    {# A v0.1 receipt has no timestamps. Read its history without upgrading storage. #}
    {% for column in mpzf.mpzf_column_info(target.database, target.schema, '_mpzf_requests') %}
      {% if column[0] | lower == 'activated_at' %}
        {% set receipts.has_activation_time = true %}
      {% endif %}
    {% endfor %}
  {% endif %}
  {% if include_activation_time %}
    {% if receipts.has_activation_time %}
      select * from (
        {{ mpzf.mpzf_change_log_sql(name, change_log, mpzf.mpzf_relation('_mpzf_requests')) }}
      ) mpzf_images
    {% else %}
      select *, cast(null as {{ mpzf.mpzf_request_time_type() }}) as "_mpzf_activated_at"
      from {{ change_log }}
    {% endif %}
  {% else %}
    select * from {{ change_log }}
  {% endif %}
  where "_mpzf_seq" > {{ bounds[0] }}
    and "_mpzf_seq" <=
    {% if bounds[1] is not none %}
      {{ bounds[1] }}
    {% else %}
      (select checkpoint from {{ mpzf.mpzf_relation('_mpzf_objects') }}
       where {{ mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) }} and state = 'Ready')
    {% endif %}
  order by "_mpzf_seq", "_mpzf_row", "_mpzf_part"
{%- endmacro %}

{% macro mpzf_delta(name, after=none, through=none) -%}
  {% set row = mpzf.mpzf_require_ready(name) %}
  {% set definition = fromjson(row[0]) %}
  {% set bounds = mpzf.mpzf_delta_bounds(name, after, through, row[4] | int) %}
  {% set sql %}
    select "_mpzf_seq", "_mpzf_row", "_mpzf_part", "_mpzf_image"
      {% for column in definition.columns %}
        {% if column.type == 'int64' or column.type.startswith('decimal(') %}
          , cast({{ mpzf.mpzf_q(column.name) }} as varchar)
        {% else %}
          , {{ mpzf.mpzf_q(column.name) }}
        {% endif %}
      {% endfor %}
    from ({{ mpzf.mpzf_bounded_delta_sql(name, bounds[0], bounds[1]) }}) mpzf_bounded
    order by "_mpzf_seq", "_mpzf_row", "_mpzf_part"
  {% endset %}
  {% for image in run_query(sql).rows %}
    {% set data = {} %}
    {% for column in definition.columns %}
      {% set value = image[loop.index0 + 4] %}
      {% if value is not none and column.type == 'int64' %}
        {% set value = value | int %}
      {% elif value is not none and column.type.startswith('decimal(') %}
        {# DuckDB can render DECIMAL(p,p) as .5 or -.5. Preserve every fractional digit. #}
        {% if value.startswith('.') %}
          {% set value = '0' ~ value %}
        {% elif value.startswith('-.') %}
          {% set value = '-0' ~ value[1:] %}
        {% endif %}
      {% endif %}
      {% do data.update({column.name: value}) %}
    {% endfor %}
    {% do mpzf.mpzf_emit({'type': 'change', 'object': name, 'seq': image[0] | int, 'row': image[1] | int,
        'part': image[2] | int, 'image': image[3], 'data': data}) %}
  {% endfor %}
  {% do mpzf.mpzf_emit({'type': 'checkpoint', 'cursor': name ~ '@' ~ bounds[1]}) %}
{%- endmacro %}
