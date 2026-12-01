{{ config(severity = 'warn') }}
-- Warn about people with no working email or phone (e.g. after numbers were marked invalid).
select c.contact_id, c.first_name, c.last_name
from {{ source('core', 'contacts') }} c
where not exists (select 1 from {{ source('core', 'contact_points') }} cp
                   where cp.contact_id = c.contact_id and cp.invalidated_at is null)
