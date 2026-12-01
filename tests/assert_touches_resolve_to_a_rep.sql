{{ config(severity = 'warn') }}
-- A synced touch names a rep (sdr_email) that isn't mapped to anyone in core.reps / rep_identities.
-- Fix by adding the rep or their tool ID; until then their activity is missing from scorecards.
select sdr_email, source_system, count(*) as touches
from {{ source('core', 'touches') }}
where sdr_email is not null and rep_id is null
group by sdr_email, source_system
