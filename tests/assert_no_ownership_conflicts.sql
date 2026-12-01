-- One list, one SDR; one company, one SDR. Fails if any lead or company breaks that.
select * from {{ ref('ownership_conflicts') }}
