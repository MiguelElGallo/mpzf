{% macro duckdb__run_probe(setup, statements, rollback_check, commit_check, prefix, marker) %}
  {% set batch %}
    {{ setup }}
    begin transaction;
    {% for sql in statements %}{{ sql }};{% endfor %}
    rollback;
    create temporary table {{ prefix }}rollback_check as {{ rollback_check }};
    begin transaction;
    {% for sql in statements %}{{ sql }};{% endfor %}
    commit;
    with committed as ({{ commit_check }})
    select case
      when not coalesce(previous.passed, false) then error('Rollback state did not match')
      when not coalesce(committed.passed, false) then error('Committed state or change images did not match')
      else '{{ marker }}'
    end as marker
    from {{ prefix }}rollback_check as previous cross join committed
  {% endset %}
  {{ return(run_query(batch)) }}
{% endmacro %}

{% macro snowflake__run_probe(setup, statements, rollback_check, commit_check, prefix, marker) %}
  {% set block %}
    execute immediate $$
    declare
      verified boolean;
      transaction_open boolean default false;
      rollback_mismatch exception (-20001, 'Rollback state did not match');
      commit_mismatch exception (-20002, 'Committed state or change images did not match');
    begin
      {{ setup }}
      begin transaction;
      transaction_open := true;
      {% for sql in statements %}{{ sql }};{% endfor %}
      rollback;
      transaction_open := false;
      select passed into :verified from ({{ rollback_check }});
      if (not coalesce(verified, false)) then
        raise rollback_mismatch;
      end if;
      begin transaction;
      transaction_open := true;
      {% for sql in statements %}{{ sql }};{% endfor %}
      commit;
      transaction_open := false;
      select passed into :verified from ({{ commit_check }});
      if (not coalesce(verified, false)) then
        raise commit_mismatch;
      end if;
      return '{{ marker }}';
    exception
      when other then
        if (transaction_open) then
          rollback;
        end if;
        raise;
    end;
    $$
  {% endset %}
  {{ return(run_query(block)) }}
{% endmacro %}

{% macro activation_smoke() %}
  {% if not execute or flags.WHICH != 'run-operation' %}
    {{ return('') }}
  {% endif %}
  {% if target.type not in ['duckdb', 'snowflake'] %}
    {{ exceptions.raise_compiler_error('This transaction probe supports DuckDB and Snowflake.') }}
  {% endif %}
  {% set prefix = 'mpzf_probe_' ~ invocation_id | replace('-', '') ~ '_' %}
  {% set inbound = prefix ~ 'inbound' %}
  {% set active = prefix ~ 'active' %}
  {% set changes = prefix ~ 'changes' %}
  {% set receipt = prefix ~ 'receipt' %}
  {% set fields = 'order_id varchar, line_no integer, amount integer' %}
  {% set setup %}
    create temporary table {{ inbound }} (source_row integer, {{ fields }});
    create temporary table {{ active }} ({{ fields }});
    create temporary table {{ changes }} (part integer, source_row integer, {{ fields }});
    create temporary table {{ receipt }} (active_through integer);
    insert into {{ active }} values ('A', 1, 100), ('A', 2, 9);
    insert into {{ inbound }} values (1, 'A', 1, 115), (2, 'A', 1, 125);
    insert into {{ receipt }} values (1);
  {% endset %}

  {% set write_images %}
    insert into {{ changes }}
    with winners as (
      select * from {{ inbound }}
      qualify row_number() over (partition by order_id, line_no order by source_row desc) = 1
    ), compared as (
      select w.source_row, w.order_id, w.line_no, a.amount as old_amount, w.amount as new_amount
      from winners w join {{ active }} a on a.order_id = w.order_id and a.line_no = w.line_no
      where a.amount is distinct from w.amount
    )
    select 0, source_row, order_id, line_no, old_amount from compared
    union all
    select 1, source_row, order_id, line_no, new_amount from compared
  {% endset %}
  {% set update_active %}
    update {{ active }} as a set amount = c.amount from {{ changes }} as c
    where c.part = 1 and a.order_id = c.order_id and a.line_no = c.line_no
  {% endset %}
  {% set statements = [write_images, update_active, 'delete from ' ~ inbound, 'update ' ~ receipt ~ ' set active_through = 2'] %}

  {% set rollback_check %}
    select
      (select count(*) from {{ active }}) = 2
      and (select count(*) from {{ active }} where order_id = 'A' and line_no = 1 and amount = 100) = 1
      and (select count(*) from {{ active }} where order_id = 'A' and line_no = 2 and amount = 9) = 1
      and (select count(*) from {{ inbound }}) = 2
      and (select count(*) from {{ inbound }}
           where order_id = 'A' and line_no = 1
             and ((source_row = 1 and amount = 115) or (source_row = 2 and amount = 125))) = 2
      and (select count(*) from {{ changes }}) = 0
      and (select active_through from {{ receipt }}) = 1
      as passed
  {% endset %}
  {% set commit_check %}
    select
      (select count(*) from {{ active }}) = 2
      and (select count(*) from {{ active }} where order_id = 'A' and line_no = 1 and amount = 125) = 1
      and (select count(*) from {{ active }} where order_id = 'A' and line_no = 2 and amount = 9) = 1
      and (select count(*) from {{ inbound }}) = 0
      and (select count(*) from {{ changes }}) = 2
      and (select count(*) from {{ changes }}
           where part = 0 and source_row = 2 and order_id = 'A' and line_no = 1 and amount = 100) = 1
      and (select count(*) from {{ changes }}
           where part = 1 and source_row = 2 and order_id = 'A' and line_no = 1 and amount = 125) = 1
      and (select active_through from {{ receipt }}) = 2
      as passed
  {% endset %}
  {% set marker = 'MPZF_ACTIVATION_SMOKE_OK_' ~ invocation_id | replace('-', '') %}
  {% set result = adapter.dispatch('run_probe', 'mpzf_probe')(
    setup, statements, rollback_check, commit_check, prefix, marker
  ) %}
  {% if result is none or result.rows | length != 1 or result.rows[0][0] != marker %}
    {{ exceptions.raise_compiler_error('Activation smoke did not return the expected success marker: ' ~ marker) }}
  {% endif %}
  {% do print(marker ~ ' ' ~ target.type ~ ' rollback=verified commit=verified images=100,125') %}
{% endmacro %}
