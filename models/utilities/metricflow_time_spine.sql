-- One row per day, 2023-2028. dbt's semantic layer (MetricFlow) needs a time
-- spine to place metrics on a calendar; nothing else uses this table.
select d::date as date_day
from generate_series(date '2023-01-01', date '2028-12-31', interval '1 day') as d
