{{ config(severity = 'warn') }}
-- A file was ingested more than a day ago but core.load_list never ran on it.
select file_name, list_id, received_at
from {{ source('raw', 'deliveries') }}
where status = 'received'
  and received_at < now() - interval '1 day'
