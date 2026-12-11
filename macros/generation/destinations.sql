{% macro mpzf_reserved_relation_name(identifier) -%}
  {% set identifier = identifier | lower %}
  {{ return(identifier in ['_mpzf_guard', '_mpzf_objects', '_mpzf_requests', '_mpzf_request_parts']
      or modules.re.fullmatch('[a-z][a-z0-9_]{0,62}__(inbound|active|change_log)', identifier) is not none) }}
{%- endmacro %}

{% macro mpzf_check_destinations() -%}
  {% if execute %}
    {% if graph.nodes is not mapping %}
      {{ exceptions.raise_compiler_error('MPZF_BACKEND cannot inspect the resolved dbt graph') }}
    {% endif %}
    {% if target.database is not string or not target.database or target.schema is not string or not target.schema %}
      {{ exceptions.raise_compiler_error('MPZF_BACKEND cannot inspect the target database and schema') }}
    {% endif %}
    {% for node_id, node in graph.nodes.items() %}
      {% if node.resource_type is not string %}
        {{ exceptions.raise_compiler_error('MPZF_BACKEND cannot inspect resource type for ' ~ node_id) }}
      {% endif %}
      {% if node.resource_type in ['model', 'seed', 'snapshot']
          and node.config.enabled != false and node.config.materialized != 'ephemeral' %}
        {% if node.database is not string or not node.database or node.schema is not string or not node.schema
            or node.alias is not string or not node.alias or node.relation_name is not string or not node.relation_name %}
          {{ exceptions.raise_compiler_error('MPZF_BACKEND cannot inspect resolved destination for ' ~ node_id) }}
        {% endif %}
        {% if node.database | lower == target.database | lower and node.schema | lower == target.schema | lower
            and mpzf.mpzf_reserved_relation_name(node.alias) %}
          {{ mpzf.mpzf_error(node_id ~ ' resolves to a reserved physical relation name: ' ~ node.relation_name
              ~ '. Change its alias or move it outside the MPZF storage schema.') }}
        {% endif %}
      {% endif %}
    {% endfor %}
  {% endif %}
  select 1
{%- endmacro %}
