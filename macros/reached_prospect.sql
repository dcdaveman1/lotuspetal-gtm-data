{#
  The one definition of "we reached the prospect" (Dave, Dec 1): a call logged Connected or Meeting booked.
  A gatekeeper message (Left live message) is a connect for the connect-rate metrics, but it is NOT reaching
  the prospect: the lead stays in the Dial segment and counts as an unanswered attempt toward Unresponsive.
  Usage: where {{ reached_prospect('t') }}   (t = an alias of core.touches)
#}
{% macro reached_prospect(alias) -%}
({{ alias }}.touch_type = 'connect' and {{ alias }}.outcome is distinct from 'Left live message')
{%- endmacro %}
