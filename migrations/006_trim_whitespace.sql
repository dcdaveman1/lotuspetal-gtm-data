-- =====================================================================
-- Migration 006: treat tabs, carriage returns and line breaks as blank space
-- Run after 005. Files saved from Excel or Windows end each line with \r\n;
-- a stray \r on the last column made valid values like 'Medium' fail checks.
-- csv_val is used for every value the loader reads, so this one change covers all of them.
-- =====================================================================
create or replace function core.csv_val(d jsonb, k text) returns text
language sql immutable as $$ select nullif(btrim(d ->> k, E' \t\r\n'), '') $$;
