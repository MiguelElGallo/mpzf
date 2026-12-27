{% macro mpzf_error(message) -%}
  {{ exceptions.raise_compiler_error('MPZF_INPUT ' ~ message) }}
{%- endmacro %}

{% macro mpzf_identifier(value, label) -%}
  {% if value is not string or not modules.re.fullmatch('[a-z][a-z0-9_]{0,62}', value) %}
    {{ mpzf.mpzf_error('invalid ' ~ label ~ ': ' ~ value) }}
  {% endif %}
  {{ return(value) }}
{%- endmacro %}

{% macro mpzf_definition(name, primary_key, columns) -%}
  {% do mpzf.mpzf_identifier(name, 'object name') %}
  {% if primary_key is string or primary_key is mapping or primary_key is not sequence or not primary_key
     or columns is string or columns is mapping or columns is not sequence or not columns %}
    {{ mpzf.mpzf_error('provide nonempty primary_key and columns lists') }}
  {% endif %}
  {% set validated = {} %}
  {% for column in columns %}
    {% if column is not mapping or 'name' not in column or 'type' not in column
       or column | length != (3 if 'nullable' in column else 2) %}
      {{ mpzf.mpzf_error('each column requires name, type, and optional nullable') }}
    {% endif %}
    {% set col = mpzf.mpzf_identifier(column.name, 'column name') %}
    {% set nullable = column.get('nullable', false) %}
    {% if col in validated or nullable not in [true, false] or nullable is number %}
      {{ mpzf.mpzf_error('duplicate column or invalid nullable flag: ' ~ col) }}
    {% endif %}
    {% set kind = column.type %}
    {% if kind not in ['text', 'bool', 'int64'] %}
      {% set decimal = modules.re.fullmatch('decimal\\(([1-9][0-9]?),([0-9]|[1-9][0-9])\\)', kind) if kind is string else none %}
      {% set dimensions = kind[8:-1].split(',') if decimal else ['0', '0'] %}
      {% if not decimal or dimensions[0] | int > 38 or dimensions[1] | int > 37 or dimensions[1] | int > dimensions[0] | int %}
        {{ mpzf.mpzf_error('invalid type for ' ~ col ~ ': ' ~ kind) }}
      {% endif %}
    {% endif %}
    {% do validated.update({col: {'name': col, 'type': kind, 'nullable': nullable}}) %}
  {% endfor %}
  {% set keys = [] %}
  {% for key in primary_key %}
    {% do mpzf.mpzf_identifier(key, 'key column') %}
    {% if key not in validated or key in keys or validated[key].nullable %}
      {{ mpzf.mpzf_error('missing, duplicate or nullable key column: ' ~ key) }}
    {% endif %}
    {% do keys.append(key) %}
  {% endfor %}
  {{ return({'name': name, 'primary_key': keys, 'columns': validated.values() | list}) }}
{%- endmacro %}

{% macro mpzf_request_id(value) -%}
  {% if value is not string or not value or modules.re.search('\\x00', value) %}
    {{ mpzf.mpzf_error('request_id must be a nonempty string without NUL') }}
  {% endif %}
{%- endmacro %}

{% macro mpzf_integer(value, label, min_value=0, max_value=9223372036854775807) -%}
  {% if value is not integer or value < min_value or value > max_value %}
    {{ mpzf.mpzf_error('invalid ' ~ label) }}
  {% endif %}
  {{ return(value) }}
{%- endmacro %}

{% macro mpzf_cursor(name, cursor, default_value) -%}
  {% if cursor is none %}
    {{ return(default_value) }}
  {% endif %}
  {% if cursor is string %}
    {% set match = modules.re.fullmatch(name ~ '@(0|[1-9][0-9]{0,18})', cursor) %}
    {% if not match %}
      {{ mpzf.mpzf_error('invalid cursor for ' ~ name ~ ': ' ~ cursor) }}
    {% endif %}
    {% set cursor = cursor.split('@')[1] | int %}
  {% endif %}
  {{ return(mpzf.mpzf_integer(cursor, 'cursor')) }}
{%- endmacro %}

{% macro mpzf_q(value) -%}
  "{{ value | replace('"', '""') }}"
{%- endmacro %}

{% macro mpzf_literal(value) -%}
  '{{ (value | string | replace('\\', '\\\\') if target.type == 'snowflake' else value | string) | replace("'", "''") }}'
{%- endmacro %}

{% macro mpzf_relation(identifier, schema=none, database=none) -%}
  {% set database = database if database is not none else target.database %}
  {% set schema = schema if schema is not none else target.schema %}
  {{ mpzf.mpzf_q(database) }}.{{ mpzf.mpzf_q(schema) }}.{{ mpzf.mpzf_q(identifier) }}
{%- endmacro %}

{% macro mpzf_type(kind) -%}
  {{ adapter.dispatch('mpzf_type', 'mpzf')(kind) }}
{%- endmacro %}

{% macro default__mpzf_type(kind) -%}
  {{ {'text': 'varchar', 'bool': 'boolean', 'int64': 'bigint'}.get(kind, kind) }}
{%- endmacro %}

{% macro snowflake__mpzf_type(kind) -%}
  {{ {'text': "varchar collate 'utf8'", 'bool': 'boolean', 'int64': 'number(19,0)'}.get(kind, kind) }}
{%- endmacro %}

{% macro mpzf_bytes(value) -%}
  {{ adapter.dispatch('mpzf_bytes', 'mpzf')(value) }}
{%- endmacro %}

{% macro duckdb__mpzf_bytes(value) -%}
  encode({{ value }})
{%- endmacro %}

{% macro snowflake__mpzf_bytes(value) -%}
  to_binary({{ value }}, 'UTF-8')
{%- endmacro %}

{% macro mpzf_equal(left, right) -%}
  {{ mpzf.mpzf_bytes(left) }} = {{ mpzf.mpzf_bytes(right) }}
{%- endmacro %}

{% macro mpzf_emit(data) -%}
  {# Keep each JSON record intact for readers that split on Unicode line breaks. #}
  {% set payload = tojson(data) | replace('\u0085', '\\u0085')
      | replace('\u2028', '\\u2028') | replace('\u2029', '\\u2029') %}
  {% do log('MPZF_RESULT ' ~ payload, info=true) %}
{%- endmacro %}

{% macro mpzf_writer_supported() -%}
  {% if target.type not in ['duckdb', 'snowflake'] %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND Unsupported write adapter: ' ~ target.type) }}
  {% elif target.type == 'snowflake' %}
    {% set setting = run_query("show parameters like 'QUOTED_IDENTIFIERS_IGNORE_CASE' in session").rows %}
    {% if setting | length != 1 or setting[0][0] != 'QUOTED_IDENTIFIERS_IGNORE_CASE'
        or setting[0][1] | string | lower != 'false' %}
      {{ exceptions.raise_compiler_error('MPZF_BACKEND Snowflake requires QUOTED_IDENTIFIERS_IGNORE_CASE = FALSE') }}
    {% endif %}
  {% endif %}
  {% do mpzf.mpzf_require_target_schema() %}
{%- endmacro %}

{% macro mpzf_require_target_schema() -%}
  {% set query %}
    select count(*)
    from {% if target.type == 'snowflake' %}{{ mpzf.mpzf_q(target.database) }}.{% endif %}information_schema.schemata
    where {{ mpzf.mpzf_equal('catalog_name', mpzf.mpzf_literal(target.database)) }}
      and {{ mpzf.mpzf_equal('schema_name', mpzf.mpzf_literal(target.schema)) }}
  {% endset %}
  {% if run_query(query).rows[0][0] != 1 %}
    {{ exceptions.raise_compiler_error('MPZF_BACKEND target ' ~ mpzf.mpzf_q(target.database)
        ~ '.' ~ mpzf.mpzf_q(target.schema) ~ ' must be an existing schema with exact catalog spelling') }}
  {% endif %}
{%- endmacro %}

{% macro mpzf_column_info(database, schema, identifier) -%}
  {{ return(mpzf.mpzf_columns_by_table(database, schema, [identifier])[identifier]) }}
{%- endmacro %}

{% macro mpzf_columns_by_table(database, schema, identifiers) -%}
  {# Fetch all managed column layouts in one catalog query per write. #}
  {% set result = {} %}
  {% for identifier in identifiers %}
    {% do result.update({identifier: []}) %}
  {% endfor %}
  {% set sql %}
    select column_name, data_type, numeric_precision, numeric_scale, is_nullable, table_name
    from {% if target.type == 'snowflake' %}{{ mpzf.mpzf_q(database) }}.{% endif %}information_schema.columns
    where {{ mpzf.mpzf_equal('table_catalog', mpzf.mpzf_literal(database)) }}
      and {{ mpzf.mpzf_equal('table_schema', mpzf.mpzf_literal(schema)) }}
      and (
        {% for identifier in identifiers %}
          {{ mpzf.mpzf_equal('table_name', mpzf.mpzf_literal(identifier)) }}{{ ' or ' if not loop.last }}
        {% endfor %}
      )
  {% endset %}
  {% for row in run_query(sql).rows %}
    {% do result[row[5]].append(row) %}
  {% endfor %}
  {{ return(result) }}
{%- endmacro %}

{% macro mpzf_matches_type(column, kind, strict_int64=false) -%}
  {% set datatype = column[1] | upper %}
  {% if kind == 'text' %}
    {{ return(datatype in ['VARCHAR', 'TEXT']) }}
  {% elif kind == 'bool' %}
    {{ return(datatype == 'BOOLEAN') }}
  {% elif kind == 'timestamp_tz' %}
    {{ return(datatype in ['TIMESTAMP_TZ', 'TIMESTAMP WITH TIME ZONE']) }}
  {% elif kind == 'int64' %}
    {% if target.type == 'duckdb' %}
      {{ return(datatype == 'BIGINT') }}
    {% endif %}
    {{ return(datatype == 'NUMBER' and column[3] | int == 0
        and (not strict_int64 or column[2] | int == 19)) }}
  {% endif %}
  {% set dimensions = kind[8:-1].split(',') %}
  {{ return((datatype.startswith('DECIMAL(') or datatype == 'NUMBER')
      and column[2] | int == dimensions[0] | int and column[3] | int == dimensions[1] | int) }}
{%- endmacro %}
