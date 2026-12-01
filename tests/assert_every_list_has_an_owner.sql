-- Every loaded list must belong to one SDR.
select list_id
from {{ source('core', 'source_lists') }}
where owner_rep_id is null
