{#
  Access security for the marts. Groups and their column/table access are in
  var('mart_access') (dbt_project.yml); which rows a member sees is data in
  seeds/region_access.csv (countries) and seeds/owner_access.csv (own accounts).

  secure_mart() is a post-hook on each mart (configured in
  models/marts/_marts.yml):

    country_column  Column with the row's country. Rows are visible to roles
                    that region_access gives that country (or '*').
    owner_column    Column with the row's sales owner. Rows are visible to
                    logins whose scope includes that owner: the person the
                    login is (owner_access) and everyone below them in the
                    sales organisation (security.owner_scope).
                    With both set, either rule lets a row through. With
                    neither, there is no row filter (e.g. dim_products).
    pii_columns     Columns only groups with pii: true may select.

  A group is granted the table if its `models` or `extra_models` list
  includes it, or if it has no `models` list and the table is not in
  var('restricted_models') (marts only named groups may see, such as the
  sales performance report). dbt drops and recreates mart tables on every run, which
  removes grants and policies, so this runs every time. The table owner (the
  dbt user) bypasses row-level security, so downstream models see all rows.

  Models that use it must depend on the access tables:
    -- depends_on: {{ ref('region_access') }} {{ ref('owner_scope') }}
#}
{% macro secure_mart(country_column=none, owner_column=none, pii_columns=[]) %}
    {%- set granted = [] -%}
    {%- set full = [] -%}
    {%- set limited = [] -%}
    {%- set restricted = var('restricted_models', []) -%}
    {%- for role, cfg in var('mart_access').items() -%}
        {%- set listed = this.identifier in (cfg.get('models') or []) + (cfg.get('extra_models') or []) -%}
        {%- if listed or (cfg.get('models') is none and this.identifier not in restricted) -%}
            {%- do granted.append(role) -%}
            {%- if cfg.get('pii', false) or not pii_columns -%}
                {%- do full.append(role) -%}
            {%- else -%}
                {%- do limited.append(role) -%}
            {%- endif -%}
        {%- endif -%}
    {%- endfor -%}
    {%- set table = adapter.quote(this.identifier) -%}

    {#- USAGE on the schema is granted once in on-run-end (grant_layer_access);
        granting it here from parallel threads fails with "tuple concurrently updated". #}
    {%- if full %}
    grant select on {{ this }} to {{ full | join(', ') }};
    {%- endif %}

    {%- if limited %}
        {#- Column grants: every column except the PII ones. Columns are looked
            up at run time, so new columns are granted automatically. -#}
        {%- set pii = pii_columns | map('lower') | list -%}
        {%- set allowed = [] -%}
        {%- if execute -%}
            {%- for col in adapter.get_columns_in_relation(this) -%}
                {%- if col.name | lower not in pii -%}
                    {%- do allowed.append(adapter.quote(col.name)) -%}
                {%- endif -%}
            {%- endfor -%}
        {%- endif %}
        {%- if allowed %}
    grant select ({{ allowed | join(', ') }}) on {{ this }} to {{ limited | join(', ') }};
        {%- endif %}
    {%- endif %}

    {%- if country_column or owner_column %}
    alter table {{ this }} enable row level security;
        {%- if granted %}
    drop policy if exists row_access on {{ this }};
    create policy row_access on {{ this }}
        for select
        to {{ granted | join(', ') }}
        using (
            {#- Columns are qualified with the table name: unqualified, they would
                resolve to the seed's own columns inside the subquery. -#}
            {%- if country_column %}
            exists (
                select 1
                from {{ ref('region_access') }} as a
                where a.country_code in ('*', {{ table }}.{{ adapter.quote(country_column) }}::text)
                  and pg_has_role(current_user, a.role_name, 'MEMBER')
            )
            {%- endif %}
            {%- if country_column and owner_column %}
            or
            {%- endif %}
            {%- if owner_column %}
            exists (
                select 1
                from {{ ref('owner_scope') }} as o
                where o.sales_owner = {{ table }}.{{ adapter.quote(owner_column) }}
                  and pg_has_role(current_user, o.role_name, 'MEMBER')
            )
            {%- endif %}
        );
        {%- endif %}
    {%- endif %}
{% endmacro %}


{# Post-hook on the access seeds: the policies read them as the querying user. #}
{% macro grant_security_seed() %}
    grant select on {{ this }} to {{ var('mart_access').keys() | join(', ') }};
{% endmacro %}


{#
  on-run-end (once per run, so parallel threads don't collide):
  - every access group gets USAGE on the marts and security schemas;
  - engineer roles also get read access to raw, staging and intermediate
    (views there are recreated each run, so this is re-granted every time).
#}
{% macro grant_layer_access() %}
    {%- if not execute %}{{ return('') }}{% endif -%}
    {%- set everyone = var('mart_access').keys() | join(', ') -%}
    {%- set engineers = var('engineer_roles', []) | join(', ') -%}
    {%- set mart_schemas = [] -%}
    {%- set lower_schemas = [] -%}
    {%- for node in graph.nodes.values() -%}
        {%- if node.resource_type == 'model' and node.fqn[1] in ('marts', 'security') -%}
            {%- if node.schema not in mart_schemas %}{% do mart_schemas.append(node.schema) %}{% endif -%}
        {%- elif node.resource_type == 'model' -%}
            {%- if node.schema not in lower_schemas %}{% do lower_schemas.append(node.schema) %}{% endif -%}
        {%- elif node.resource_type == 'seed' -%}
            {%- if node.schema not in mart_schemas %}{% do mart_schemas.append(node.schema) %}{% endif -%}
        {%- endif -%}
    {%- endfor -%}
    {%- for source in graph.sources.values() -%}
        {%- if source.schema not in lower_schemas %}{% do lower_schemas.append(source.schema) %}{% endif -%}
    {%- endfor -%}

    {%- for s in mart_schemas %}
    grant usage on schema {{ adapter.quote(s) }} to {{ everyone }};
    {%- endfor %}
    {%- if engineers %}
        {%- for s in lower_schemas %}
    grant usage on schema {{ adapter.quote(s) }} to {{ engineers }};
    grant select on all tables in schema {{ adapter.quote(s) }} to {{ engineers }};
        {%- endfor %}
    {%- endif %}
{% endmacro %}
