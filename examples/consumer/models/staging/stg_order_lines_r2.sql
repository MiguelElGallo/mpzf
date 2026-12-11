{{ config(materialized='table') }}

select
    cast(1 as bigint) as "_mpzf_row",
    cast('upsert' as varchar) as "_mpzf_op",
    cast('A' as varchar) as "order_id",
    cast(1 as bigint) as "line_no",
    cast('115.00' as decimal(12,2)) as "amount"
union all
select
    cast(2 as bigint),
    cast('upsert' as varchar),
    cast('A' as varchar),
    cast(1 as bigint),
    cast('125.00' as decimal(12,2))
union all
select
    cast(3 as bigint),
    cast('delete' as varchar),
    cast('A' as varchar),
    cast(2 as bigint),
    cast(null as decimal(12,2))
