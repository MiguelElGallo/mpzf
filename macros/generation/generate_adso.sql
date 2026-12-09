{% macro mpzf_registered_definition(name) -%}
  {% do mpzf.mpzf_identifier(name, 'object name') %}
  {% set registry = var('mpzf_adsos', {}) %}
  {% if registry is not mapping or name not in registry %}
    {{ mpzf.mpzf_error('register ' ~ name ~ ' in vars.mpzf_adsos') }}
  {% endif %}
  {% set spec = registry[name] %}
  {% if spec is not mapping or 'primary_key' not in spec or 'columns' not in spec or spec | length != 2 %}
    {{ mpzf.mpzf_error('registered ADSO ' ~ name ~ ' requires primary_key and columns') }}
  {% endif %}
  {{ return(mpzf.mpzf_definition(name, spec.primary_key, spec.columns)) }}
{%- endmacro %}

{% macro mpzf_create_registered(name) -%}
  {% set definition = mpzf.mpzf_registered_definition(name) %}
  {% do mpzf.mpzf_create(definition.name, definition.primary_key, definition.columns) %}
{%- endmacro %}

{% macro mpzf_guard_generated_view(destination) -%}
  {% if execute %}
    {# Reserve the managed identifier forms across schemas. A custom schema can
       be the package's physical schema for another profile or invocation. #}
    {% set identifier = destination.identifier | lower %}
    {% if identifier in ['_mpzf_guard', '_mpzf_objects', '_mpzf_requests', '_mpzf_request_parts']
       or modules.re.fullmatch('[a-z][a-z0-9_]{0,62}__(inbound|active|change_log)', identifier) %}
      {{ mpzf.mpzf_error('generated ADSO view ' ~ destination
         ~ ' resolves to a reserved physical relation name; change the model alias') }}
    {% endif %}
  {% endif %}
{%- endmacro %}

{% macro generate_adso(name) -%}
  {% set definition = mpzf.mpzf_registered_definition(name) %}
  {% set name = definition.name %}
  {% set source_name = 'mpzf_' ~ name %}
  {% set tag = 'mpzf_adso_' ~ name %}
  {% set relations = {
    'inbound': 'Pending inbound rows for ' ~ name ~ '.',
    'active': 'Current active rows for ' ~ name ~ '.',
    'change_log': 'Activation change images for ' ~ name ~ '.'
  } %}
  {% set files = {} %}
  {% set open = '{{' %}
  {% set close = '}}' %}
  {% set statement_open = '{%' %}
  {% set statement_close = '%}' %}
  {% for suffix in relations %}
    {% set model = name ~ '__' ~ suffix ~ '_view' %}
    {% set sql -%}
{{ open }} config(materialized='view', alias='{{ model }}', tags=['{{ tag }}']) {{ close }}
{{ statement_open }} do mpzf.mpzf_guard_generated_view(this) {{ statement_close }}

{% if suffix == 'change_log' -%}
{{ open }} mpzf.mpzf_change_log_sql('{{ name }}', source('{{ source_name }}', 'change_log'), source('mpzf_request_catalog', 'requests')) {{ close }}
{%- else -%}
select *
from {{ open }} source('{{ source_name }}', '{{ suffix }}') {{ close }}
{%- endif %}
    {%- endset %}
    {% do files.update({(model ~ '.sql'): sql ~ '\n'}) %}
  {% endfor %}
  {% set properties -%}
version: 2

sources:
  - name: {{ source_name | tojson }}
    database: "{{ open }} target.database {{ close }}"
    schema: "{{ open }} target.schema {{ close }}"
    quoting:
      database: true
      schema: true
      identifier: true
    tables:
    {%- for suffix, description in relations.items() %}
      - name: {{ suffix | tojson }}
        identifier: {{ (name ~ '__' ~ suffix) | tojson }}
        description: {{ description | tojson }}
    {%- endfor %}

models:
  {%- for suffix, description in relations.items() %}
  - name: {{ (name ~ '__' ~ suffix ~ '_view') | tojson }}
    description: {{ description | tojson }}
  {%- endfor %}
  {%- endset %}
  {% do files.update({'_adso.yml': properties ~ '\n'}) %}
  {% do print('MPZF_ADSO_BUNDLE ' ~ tojson({'version': 1, 'name': name, 'files': files})) %}
{%- endmacro %}
