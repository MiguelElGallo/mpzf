{% macro mpzf_key_expression(column, alias) -%}
  {% set field = alias ~ '.' ~ mpzf.mpzf_q(column.name) %}
  {{ mpzf.mpzf_bytes(field) if column.type == 'text' else field }}
{%- endmacro %}

{% macro mpzf_key_join(definition, left, right) -%}
  {% for key in definition.primary_key -%}
    {% set column = definition.columns | selectattr('name', 'equalto', key) | first %}
    {{ mpzf.mpzf_key_expression(column, left) }} = {{ mpzf.mpzf_key_expression(column, right) }}
    {% if not loop.last %} and {% endif %}
  {%- endfor %}
{%- endmacro %}

{% macro mpzf_changed(definition, active, incoming) -%}
  (false
   {% for column in definition.columns if column.name not in definition.primary_key %}
     or {{ mpzf.mpzf_key_expression(column, active) }} is distinct from {{ mpzf.mpzf_key_expression(column, incoming) }}
   {% endfor %})
{%- endmacro %}

{% macro mpzf_activation_result(name, request_id, row) -%}
  {% do mpzf.mpzf_emit({'object': name, 'request_id': request_id, 'seq': row[1] | int,
    'inserted_keys': row[4] | int, 'updated_keys': row[5] | int,
    'deleted_keys': row[6] | int, 'image_count': row[7] | int, 'cursor': name ~ '@' ~ (row[1] | int)}) %}
{%- endmacro %}

{% macro mpzf_activate(name, request_id) -%}
  {% do mpzf.mpzf_writer_supported() %}
  {% do mpzf.mpzf_request_id(request_id) %}
  {% set object_row = mpzf.mpzf_require_ready(name) %}
  {% set definition = fromjson(object_row[0]) %}
  {% do mpzf.mpzf_prepare_request_storage(name, definition, object_row[1]) %}
  {% set objects = mpzf.mpzf_relation('_mpzf_objects') %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set inbound = mpzf.mpzf_relation(name ~ '__inbound') %}
  {% set active = mpzf.mpzf_relation(name ~ '__active') %}
  {% set changes = mpzf.mpzf_relation(name ~ '__change_log') %}
  {% set object_filter = mpzf.mpzf_equal('object_name', mpzf.mpzf_literal(name)) %}
  {% set request_filter = mpzf.mpzf_equal('request_id', mpzf.mpzf_literal(request_id)) %}
  {% set request = '(' ~ mpzf.mpzf_receipt_sql(name, request_id) ~ ')' %}
  {% set seq = "(select seq from " ~ request ~ " r where state = 'Loaded')" %}
  {% set fifo = mpzf.mpzf_pending_seq_sql(name) %}
  {# Check the whole interval, including any skipped cancelled requests. #}
  {% set prior_images %}
    select 1 from {{ changes }} c
    where c."_mpzf_seq" > (select checkpoint from {{ objects }} where {{ object_filter }})
      and c."_mpzf_seq" <= {{ seq }}
  {% endset %}
  {% set fifo_message %}
    {{ mpzf.mpzf_literal('MPZF_INPUT activate ' ~ name ~ ' ' ~ request_id ~ ' after earlier pending request ') }} ||
    coalesce((select request_id from {{ requests }} where {{ object_filter }} and seq = ({{ fifo }})), '')
  {% endset %}
  {% set stamp_receipt %}
    update {{ requests }} set activated_at = {{ mpzf.mpzf_event_time() }}
    where {{ object_filter }} and {{ request_filter }} and state = 'Loaded'
  {% endset %}
  {% set log_images %}
    insert into {{ changes }}
      ("_mpzf_seq", "_mpzf_row", "_mpzf_part", "_mpzf_image", {{ mpzf.mpzf_column_list(definition.columns) }})
    with ranked as (
      select i.*, row_number() over (
        partition by
          {% for key in definition.primary_key %}
            {% set column = definition.columns | selectattr('name', 'equalto', key) | first %}
            {{ mpzf.mpzf_key_expression(column, 'i') }}{% if not loop.last %}, {% endif %}
          {% endfor %}
        order by i."_mpzf_row" desc
      ) as "_mpzf_rank"
      from {{ inbound }} i where i."_mpzf_seq" = {{ seq }}
    ), differences as (
      select w.*,
        case
          when {{ mpzf.mpzf_equal('w."_mpzf_op"', "'delete'") }} then
            case when a.{{ mpzf.mpzf_q(definition.primary_key[0]) }} is not null then 'delete' end
          when a.{{ mpzf.mpzf_q(definition.primary_key[0]) }} is null then 'new'
          when {{ mpzf.mpzf_changed(definition, 'a', 'w') }} then 'update'
        end as "_mpzf_difference",
        {% for column in definition.columns %}
          a.{{ mpzf.mpzf_q(column.name) }} as {{ mpzf.mpzf_q('_mpzf_old_' ~ column.name) }}{% if not loop.last %}, {% endif %}
        {% endfor %}
      from ranked w
      left join {{ active }} a on {{ mpzf.mpzf_key_join(definition, 'w', 'a') }}
      where w."_mpzf_rank" = 1
    )
    select "_mpzf_seq", "_mpzf_row", 0,
      case when "_mpzf_difference" = 'delete' then 'delete' else 'before' end,
      {% for column in definition.columns %}
        {{ mpzf.mpzf_q('_mpzf_old_' ~ column.name) }}{% if not loop.last %}, {% endif %}
      {% endfor %}
    from differences where "_mpzf_difference" in ('delete', 'update')
    union all
    select "_mpzf_seq", "_mpzf_row",
      case when "_mpzf_difference" = 'new' then 0 else 1 end,
      case when "_mpzf_difference" = 'new' then 'new' else 'after' end,
      {{ mpzf.mpzf_column_list(definition.columns) }}
    from differences where "_mpzf_difference" in ('new', 'update')
  {% endset %}
  {% set remove_rows %}
    delete from {{ active }} using {{ changes }} c
    where c."_mpzf_seq" = {{ seq }} and c."_mpzf_image" in ('after', 'delete')
      and {{ mpzf.mpzf_key_join(definition, mpzf.mpzf_q(name ~ '__active'), 'c') }}
  {% endset %}
  {% set write_rows %}
    insert into {{ active }} ({{ mpzf.mpzf_column_list(definition.columns) }}, "_mpzf_last_changed_at")
    select {{ mpzf.mpzf_column_list(definition.columns, 'c') }}, r.activated_at
    from {{ changes }} c join {{ requests }} r on c."_mpzf_seq" = r.seq
    where {{ mpzf.mpzf_equal('r.object_name', mpzf.mpzf_literal(name)) }}
      and {{ mpzf.mpzf_equal('r.request_id', mpzf.mpzf_literal(request_id)) }} and r.state = 'Loaded'
      and c."_mpzf_image" in ('new', 'after')
  {% endset %}
  {% set discard_inbound = 'delete from ' ~ inbound ~ ' where "_mpzf_seq" = ' ~ seq %}
  {% set advance %}
    update {{ objects }} set checkpoint = {{ seq }}
    where {{ object_filter }} and {{ seq }} is not null
  {% endset %}
  {% set mark %}
    update {{ requests }} set state = 'Activated',
      inserted_keys = (select count(*) from {{ changes }} c where c."_mpzf_seq" = {{ seq }} and c."_mpzf_image" = 'new'),
      updated_keys = (select count(*) from {{ changes }} c where c."_mpzf_seq" = {{ seq }} and c."_mpzf_image" = 'after'),
      deleted_keys = (select count(*) from {{ changes }} c where c."_mpzf_seq" = {{ seq }} and c."_mpzf_image" = 'delete'),
      image_count = (select count(*) from {{ changes }} c where c."_mpzf_seq" = {{ seq }})
    where {{ object_filter }} and {{ request_filter }} and state = 'Loaded'
  {% endset %}
  {% do mpzf.mpzf_transaction([
    mpzf.mpzf_guard(), mpzf.mpzf_guard_check(),
    mpzf.mpzf_assert('exists (select 1 from ' ~ request ~ ' r)', 'unknown request ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert_not_cancelled(name, request_id, request),
    mpzf.mpzf_assert("exists (select 1 from " ~ request ~ " r where state in ('Loaded', 'Activated'))",
      'request input is still being written: ' ~ name ~ ' ' ~ request_id),
    mpzf.mpzf_assert(seq ~ ' is null or ' ~ seq ~ ' = (' ~ fifo ~ ')', fifo_message, expression=true),
    mpzf.mpzf_assert_inbound(definition, request_id, request, seq),
    mpzf.mpzf_assert(seq ~ ' is null or exists (select 1 from ' ~ objects ~ ' where ' ~ object_filter
      ~ ' and checkpoint < ' ~ seq ~ ' and last_load_seq >= ' ~ seq ~ ')',
      'request sequence is outside the pending range for ' ~ name, 'BACKEND'),
    mpzf.mpzf_assert('not exists (' ~ prior_images ~ ')',
      'change log already contains unpublished images for ' ~ name, 'BACKEND'),
    stamp_receipt, log_images, remove_rows, write_rows, discard_inbound, advance, mark
  ]) %}
  {% do mpzf.mpzf_activation_result(name, request_id, mpzf.mpzf_saved_request(name, request_id)) %}
{%- endmacro %}
