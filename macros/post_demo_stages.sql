{# Stages that can only be reached after a demo happened (025). A deal in any of them counts as a completed
   demo even if nobody moved it through Demo Completed. Keep in step with core.apply_hubspot_sync(). #}
{% macro post_demo_stages() -%}
('pilot_scheduled', 'pilot_no_show', 'pilot_completed', 'msa_sent', 'closed_won')
{%- endmacro %}
