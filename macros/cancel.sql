{% macro mpzf_cancel_load(name, request_id, reason) -%}
  {% do mpzf.mpzf_writer_supported() %}
  {% do mpzf.mpzf_request_id(request_id) %}
  {% if reason is not string or not (reason | trim) or modules.re.search('\\x00', reason) %}
    {{ mpzf.mpzf_error('reason must be a nonblank string without NUL') }}
  {% endif %}
  {% set object_row = mpzf.mpzf_require_ready(name) %}
  {% set columns = mpzf.mpzf_request_columns() %}
  {% if 'cancelled_at' not in columns or 'cancel_reason' not in columns %}
    {{ mpzf.mpzf_error('provision the ADSO before cancelling requests: ' ~ name) }}
  {% endif %}
  {% if not mpzf.mpzf_matches_type(columns['cancelled_at'], 'timestamp_tz')
      or not mpzf.mpzf_matches_type(columns['cancel_reason'], 'text')
      or columns['cancelled_at'][4] != 'YES' or columns['cancel_reason'][4] != 'YES' %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND incompatible cancellation audit columns for ' ~ name) }}
  {% endif %}

  {# Cancellation deletes from inbound without running a storage migration. #}
  {% do mpzf.mpzf_verify_ownership([name ~ '__inbound'], object_row[1]) %}
  {% set requests = mpzf.mpzf_relation('_mpzf_requests') %}
  {% set inbound = mpzf.mpzf_relation(name ~ '__inbound') %}
  {% set request_filter = mpzf.mpzf_request_filter(name, request_id) %}
  {% set request_label = name ~ ' ' ~ request_id %}
  {% set reason_literal = mpzf.mpzf_literal(reason) %}
  {% set writing = request_filter ~ " and state = 'Writing' and sha256 is null" %}
  {% set request = '(' ~ mpzf.mpzf_receipt_sql(name, request_id) ~ ')' %}
  {% set seq = "(select seq from " ~ request ~ " r where state = 'Writing' and sha256 is null)" %}
  {% set incompatible_reason %}
    select 1 from {{ requests }} where {{ request_filter }} and state = 'Cancelled'
      and not coalesce({{ mpzf.mpzf_equal('cancel_reason', reason_literal) }}, false)
  {% endset %}
  {% set remove_rows %}
    delete from {{ inbound }}
    where "_mpzf_seq" = {{ seq }}
  {% endset %}
  {% set mark %}
    update {{ requests }} set state = 'Cancelled',
      cancelled_at = {{ mpzf.mpzf_event_time() }}, cancel_reason = {{ reason_literal }}
    where {{ writing }}
  {% endset %}
  {% do mpzf.mpzf_transaction([
    mpzf.mpzf_guard(), mpzf.mpzf_guard_check(),
    mpzf.mpzf_assert('exists (select 1 from ' ~ requests ~ ' where ' ~ request_filter ~ ')',
      'unknown request ' ~ request_label),
    mpzf.mpzf_assert('exists (select 1 from ' ~ requests ~ ' where ' ~ request_filter
      ~ " and sha256 is null and state in ('Writing', 'Cancelled'))",
      'only a Writing multipart request can be cancelled: ' ~ request_label),
    mpzf.mpzf_assert('not exists (' ~ incompatible_reason ~ ')',
      'cancellation reason differs: ' ~ request_label),
    mpzf.mpzf_assert_inbound(fromjson(object_row[0]), request_id, request, seq),
    remove_rows, mark
  ]) %}
  {% do mpzf.mpzf_request_status_result(name, request_id, columns) %}
{%- endmacro %}
