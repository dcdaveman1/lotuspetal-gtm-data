{# True when a stage event shows the demo happened even though the deal never entered Demo Completed
   (025, 026): Pilot Scheduled through Won, or Closed/Not Moving Ahead unless the stage right before it was
   Demo No Show. `prev` is the deal's previous stage (lag over entered_at). Keep in step with
   core.apply_hubspot_sync(). #}
{% macro implies_demo(stage, prev) -%}
({{ stage }} in ('pilot_scheduled', 'pilot_no_show', 'pilot_completed', 'msa_sent', 'closed_won')
 or ({{ stage }} = 'closed_lost' and {{ prev }} is distinct from 'demo_no_show'))
{%- endmacro %}
