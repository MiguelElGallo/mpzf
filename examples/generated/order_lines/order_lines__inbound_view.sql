{{ config(materialized='view', alias='order_lines__inbound_view', tags=['mpzf_adso_order_lines']) }}
{% do mpzf.mpzf_guard_generated_view(this) %}

select *
from {{ source('mpzf_order_lines', 'inbound') }}
