{{ config(materialized='view', alias='order_lines__change_log_view', tags=['mpzf_adso_order_lines']) }}
{% do mpzf.mpzf_guard_generated_view(this) %}

{{ mpzf.mpzf_change_log_sql('order_lines', source('mpzf_order_lines', 'change_log'), source('mpzf_request_catalog', 'requests')) }}
