{#
  Runs after every dbt run/build (on-run-end in dbt_project.yml).

  Why: on Postgres, dbt replaces a view by renaming the old one and dropping it with CASCADE.
  Anything that depends on the old view is dropped with it, and dbt still reports success.
  A full `dbt build` rebuilds every dependent in order, but a partial run (`-s some_model`
  without the trailing +) leaves its dependents dropped: the dashboard's bi views, or
  analytics.hubspot_writeback_plan, which the HubSpot sync reads.

  This check turns that silent loss into a loud failure that names what is missing.
  Fix: `dbt build` (or `dbt build -s <model>+`).
#}
{% macro assert_all_models_exist() %}
  {% if execute and flags.WHICH in ('run', 'build') %}
    {% set missing = [] %}
    {% for node in graph.nodes.values()
         if node.resource_type == 'model' and node.config.enabled and node.config.materialized != 'ephemeral' %}
      {% set rel = adapter.get_relation(database=node.database, schema=node.schema, identifier=node.alias) %}
      {% if rel is none %}
        {% do missing.append(node.schema ~ '.' ~ node.alias) %}
      {% endif %}
    {% endfor %}
    {% if missing %}
      {{ exceptions.raise_compiler_error(
           "These views are missing after the run, most likely dropped because a model they depend on was "
           ~ "rebuilt without them: " ~ (missing | join(', '))
           ~ ". Run `dbt build` (or `dbt build -s <model>+`) to restore them.") }}
    {% endif %}
  {% endif %}
{% endmacro %}
