-- Run in the `development` database AS development_user, AFTER
-- 03_sample_data.sql (re-run it whenever 03 is re-run). Generates:
--
--   raw.raw_lead_assignments  the CRM's lead owner per lead: who the lead was
--                             assigned to when it came in.
--
-- Every lead is assigned to a sales rep of its region on arrival, so reps can
-- see their own open leads, not only the ones that already turned into an
-- opportunity. A lead that got an opportunity keeps the rep on its first
-- opportunity (the CRM copies the lead owner to the deal). Other leads go to
-- one of the reps covering their region at the time (new reps join in 2026,
-- as in 03). Deterministic; safe to re-run (truncates first).
--
--   psql -U development_user -d development -f setup/07_lead_assignments.sql
\set ON_ERROR_STOP on
\encoding UTF8

create table if not exists raw.raw_lead_assignments (
    lead_id integer, owner text, assigned_at timestamp
);

begin;

truncate raw.raw_lead_assignments;

create function pg_temp.rnd(seed text) returns double precision
language sql immutable as
$$ select ('x' || substr(md5(seed), 1, 8))::bit(32)::bigint / 4294967296.0 $$;

create function pg_temp.pick(arr text[], seed text) returns text
language sql immutable as
$$ select arr[1 + floor(pg_temp.rnd(seed) * array_length(arr, 1))::int] $$;

-- Reps covering a region on a given day (same teams as 03_sample_data.sql).
create function pg_temp.rep(country text, on_day date, seed text) returns text
language sql immutable as
$$
    select case
        when country in ('DK', 'SE', 'NO', 'FI', 'IS') then pg_temp.pick(
             case when on_day < date '2026-01-01'
                  then array['Anne Holm', 'Jonas Berg', 'Sofie Lund', 'Mads Krogh']
                  else array['Anne Holm', 'Jonas Berg', 'Sofie Lund', 'Mads Krogh', 'Mikko Laine'] end, seed)
        when country = 'US' then 'Emily Carter'
        else pg_temp.pick(
             case when on_day < date '2026-04-01'
                  then array['Lena Fischer', 'Pieter de Vries', 'Camille Moreau']
                  else array['Lena Fischer', 'Pieter de Vries', 'Camille Moreau', 'Marco Bianchi'] end, seed)
    end
$$;

with first_opportunity as (
    select distinct on (lead_id) lead_id, owner
    from raw.raw_opportunities
    order by lead_id, created_at, id
)
insert into raw.raw_lead_assignments
select l.id,
       coalesce(o.owner, pg_temp.rep(upper(trim(l.country_code)), l.created_at, 'lown' || l.id)),
       -- assigned within a few hours of arriving (the lead date has no time)
       l.created_at + interval '8 hours' + pg_temp.rnd('lat' || l.id) * interval '10 hours'
from raw.raw_leads l
left join first_opportunity o on o.lead_id = l.id;

commit;

select count(*) as lead_assignments,
       count(distinct owner) as owners
from raw.raw_lead_assignments;
