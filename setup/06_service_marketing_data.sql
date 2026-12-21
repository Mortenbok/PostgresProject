-- Run in the `development` database AS development_user, AFTER
-- 03_sample_data.sql (it builds on that script's customers, orders and leads),
-- with the same end_date. Generates two more raw sources:
--
--   raw.raw_support_tickets  service desk tickets (~4,000): returns, delivery
--                            questions, complaints, account changes ...;
--                            regional agents, resolution times, satisfaction
--                            scores, and a free-text subject that sometimes
--                            holds the customer's first name (personal data).
--   raw.raw_marketing_spend  weekly campaign spend per channel and country,
--                            with impressions and clicks: always-on search,
--                            paid social and newsletter, plus spend that
--                            follows the leads each channel brings in.
--
-- Deterministic: the same end_date always gives the same data. Safe to re-run
-- (truncates first). Like the other raw tables, entries are a bit messy
-- (casing, spacing, hyphens) so staging has something to clean.
--
--   psql -U development_user -d development -v end_date=2026-12-21 -f setup/06_service_marketing_data.sql
\set ON_ERROR_STOP on
\encoding UTF8

\if :{?end_date}
\else
    select current_date::text as end_date \gset
\endif
\echo Generating support tickets and marketing spend up to :end_date

create table if not exists raw.raw_support_tickets (
    id integer, customer_id integer, order_id integer,
    opened_at timestamp, closed_at timestamp,
    channel text, category text, priority text, agent text,
    satisfaction integer, subject text
);
create table if not exists raw.raw_marketing_spend (
    id integer, week_start date, channel text, country_code text,
    spend_dkk integer, impressions integer, clicks integer
);

begin;

truncate raw.raw_support_tickets, raw.raw_marketing_spend;

create temp table params as
select date '2025-01-01' as start_on, :'end_date'::date as end_on;

-- Deterministic pseudo-random number in [0, 1) from a text seed.
create function pg_temp.rnd(seed text) returns double precision
language sql immutable as
$$ select ('x' || substr(md5(seed), 1, 8))::bit(32)::bigint / 4294967296.0 $$;

-- Pick an element of an array deterministically (repeat elements to weight).
create function pg_temp.pick(arr text[], seed text) returns text
language sql immutable as
$$ select arr[1 + floor(pg_temp.rnd(seed) * array_length(arr, 1))::int] $$;

create function pg_temp.region(country text) returns text
language sql immutable as
$$ select case when country in ('DK', 'SE', 'NO', 'FI', 'IS') then 'nordics'
               when country = 'US' then 'us' else 'europe' end $$;

-- Sloppy data entry: mostly as is, sometimes lower/upper case or padded.
create function pg_temp.messy(s text, seed text) returns text
language sql immutable as
$$ select case when pg_temp.rnd(seed) < 0.04 then lower(s)
               when pg_temp.rnd(seed) < 0.06 then upper(s)
               when pg_temp.rnd(seed) < 0.08 then ' ' || s || ' '
               else s end $$;

-- ===========================================================================
-- Support tickets
-- ===========================================================================
create temp table agents (region text, names text[]);
insert into agents values
('nordics', array['Maja Lund', 'Jonas Holm', 'Sara Berg', 'Emil Strand']),
('europe',  array['Lena Vogel', 'Tom de Wit', 'Claire Roux']),
('us',      array['Kim Parker']);

create temp table cust as
select id as customer_id, first_name, created_at, upper(trim(country_code)) as country_code
from raw.raw_customers;

-- Why a customer gets in touch: most tickets follow an order.
create temp table ticket_base as
select 'o' || o.id as tkey, o.customer_id, o.id as order_id, o.ordered_at as base_on,
       case lower(o.status)
            when 'returned'  then 'Return'
            when 'cancelled' then 'Cancellation'
            else pg_temp.pick(array['Delivery', 'Delivery', 'Delivery', 'Delivery',
                                    'Product question', 'Product question', 'Product question',
                                    'Payment', 'Payment', 'Complaint', 'Complaint', 'Other'],
                              'cat' || o.id)
       end as category
from raw.raw_orders o
where (lower(o.status) = 'returned'  and pg_temp.rnd('tr' || o.id) < 0.85)
   or (lower(o.status) = 'cancelled' and pg_temp.rnd('tc' || o.id) < 0.35)
   or (lower(o.status) in ('completed', 'shipped') and pg_temp.rnd('tn' || o.id) < 0.06)
union all
-- ... and some are about the account itself (address, password, GDPR request).
select 'c' || c.customer_id, c.customer_id, null, greatest(c.created_at, p.start_on), 'Account'
from cust c cross join params p
where pg_temp.rnd('ta' || c.customer_id) < 0.12;

create temp table tickets as
with opened as (
    select b.*, c.first_name, c.country_code,
           (b.base_on
             + case b.category
                    when 'Return'       then 3 + floor(pg_temp.rnd('d' || b.tkey) * 20)
                    when 'Delivery'     then 2 + floor(pg_temp.rnd('d' || b.tkey) * 8)
                    when 'Cancellation' then floor(pg_temp.rnd('d' || b.tkey) * 2)
                    when 'Account'      then floor(pg_temp.rnd('d' || b.tkey) * 300)
                    else floor(pg_temp.rnd('d' || b.tkey) * 14) end::int
           )::timestamp
             + interval '8 hours' + pg_temp.rnd('h' || b.tkey) * interval '12 hours' as opened_at
    from ticket_base b
    join cust c using (customer_id)
),
graded as (
    select o.*,
           case when o.category = 'Complaint' and pg_temp.rnd('p' || tkey) < 0.50 then 'High'
                when o.category = 'Payment'   and pg_temp.rnd('p' || tkey) < 0.30 then 'High'
                when o.category = 'Delivery'  and pg_temp.rnd('p' || tkey) < 0.15 then 'High'
                when pg_temp.rnd('p2' || tkey) < 0.30 then 'Low'
                else 'Normal' end as priority
    from opened o
    cross join params p
    where o.opened_at < p.end_on + 1
),
timed as (
    select g.*,
           -- hours to resolve: by category, faster for high priority, and the
           -- desk got quicker in 2026 (more chat, more agents)
           case category when 'Return' then 48 when 'Delivery' then 20 when 'Payment' then 12
                         when 'Product question' then 8 when 'Complaint' then 36
                         when 'Cancellation' then 4 when 'Account' then 6 else 10 end
             * (0.3 + pg_temp.rnd('r' || tkey) * 1.7)
             * case priority when 'High' then 0.6 when 'Low' then 1.4 else 1 end
             * case when opened_at >= '2026-01-01' then 0.8 else 1 end as hours,
           case when opened_at < '2026-01-01'
                then pg_temp.pick(array['Email', 'Email', 'Email', 'Email', 'Email',
                                        'Phone', 'Phone', 'Phone', 'Phone', 'Chat', 'Chat'], 'ch' || tkey)
                else pg_temp.pick(array['Email', 'Email', 'Email', 'Phone', 'Phone',
                                        'Chat', 'Chat', 'Chat', 'Chat'], 'ch' || tkey)
           end as channel
    from graded g
)
select t.*,
       case when t.opened_at + t.hours * interval '1 hour' < p.end_on + 1
            then t.opened_at + t.hours * interval '1 hour' end as closed_at,
       pg_temp.pick(a.names, 'ag' || t.tkey) as agent
from timed t
cross join params p
join agents a on a.region = pg_temp.region(t.country_code);

insert into raw.raw_support_tickets
select row_number() over (order by opened_at, tkey)::int,
       customer_id,
       order_id,
       date_trunc('minute', opened_at),
       date_trunc('minute', closed_at),
       pg_temp.messy(channel, 'mch' || tkey),
       pg_temp.messy(category, 'mca' || tkey),
       pg_temp.messy(priority, 'mpr' || tkey),
       agent,
       -- a bit over half answer the survey; slow or complaint tickets score lower
       case when closed_at is not null and pg_temp.rnd('s' || tkey) < 0.55 then
            least(5, greatest(1, 5
                - case when hours > 72 then 2 when hours > 24 then 1 else 0 end
                - case when category = 'Complaint' then 1 else 0 end
                + floor(pg_temp.rnd('s2' || tkey) * 3)::int - 1))
       end,
       -- free text, as typed by the customer or agent: sometimes holds a first name
       case when pg_temp.rnd('nm' || tkey) < 0.4 then first_name || ': ' else '' end
       || case category
            when 'Return'           then 'Return of order ' || order_id
            when 'Cancellation'     then 'Please cancel order ' || order_id
            when 'Delivery'         then 'Where is my order ' || order_id || '?'
            when 'Product question' then 'Question about an item in order ' || order_id
            when 'Payment'          then 'Charged twice for order ' || order_id
            when 'Complaint'        then 'Damaged item in order ' || order_id
            when 'Account'          then pg_temp.pick(array['Change of delivery address', 'Cannot log in',
                                                            'Please delete my data', 'Update my email'], 'acc' || tkey)
            else 'Other question about order ' || order_id end
from tickets;

-- ===========================================================================
-- Marketing spend: one row per week, channel and country with spend.
-- ===========================================================================
-- Cost per lead by channel (DKK); paid social gets dearer in 2026.
create temp table channels (channel text, label text, cpl int, cpl_2026 int, base int,
                            impressions_per_dkk numeric, ctr numeric);
insert into channels values
('web',         'Web',         180, 190, 300, 25,  0.040),
('paid_social', 'Paid Social', 260, 330, 400, 60,  0.012),
('newsletter',  'Newsletter',   40,  40,  50, 200, 0.030),
('trade_show',  'Trade Show',  900, 950,   0, null, null),
('outbound',    'Outbound',    450, 470,   0, null, null),
('referral',    'Referral',     60,  60,   0, null, null),
('partner',     'Partner',     500, 500,   0, null, null),
('webinar',     'Webinar',     220, 220,   0, null, null);

create temp table lead_weeks as
select date_trunc('week', created_at)::date as week_start,
       lower(regexp_replace(trim(lead_source), '[\s-]+', '_', 'g')) as channel,
       upper(trim(country_code)) as country_code,
       count(*) as leads
from raw.raw_leads
group by 1, 2, 3;

-- Markets advertise from the week of their first lead.
create temp table markets as
select country_code, min(week_start) as from_week from lead_weeks group by 1;

create temp table spend as
with grid as (
    -- always-on channels run every week in every open market ...
    select w::date as week_start, ch.channel, m.country_code
    from params p
    cross join generate_series(date_trunc('week', p.start_on), p.end_on, interval '1 week') w
    cross join channels ch
    join markets m on m.from_week <= w::date
    where ch.base > 0
    union
    -- ... the others only in weeks they brought in leads
    select week_start, channel, country_code from lead_weeks
)
select g.week_start, g.channel, g.country_code, ch.label, ch.impressions_per_dkk, ch.ctr,
       round((coalesce(l.leads, 0)
                * case when g.week_start >= '2026-01-01' then ch.cpl_2026 else ch.cpl end
              + ch.base * case when g.country_code in ('DK', 'DE', 'SE') then 1.5 else 1 end)
             * (0.7 + pg_temp.rnd('sp' || g.week_start || g.channel || g.country_code) * 0.6))::int as spend_dkk
from grid g
join channels ch using (channel)
left join lead_weeks l using (week_start, channel, country_code);

insert into raw.raw_marketing_spend
select row_number() over (order by week_start, channel, country_code)::int,
       week_start,
       case when pg_temp.rnd('mc' || week_start || channel || country_code) < 0.05
            then lower(replace(label, ' ', '-'))
            else pg_temp.messy(label, 'ml' || week_start || channel || country_code) end,
       case when pg_temp.rnd('mk' || week_start || channel || country_code) < 0.05
            then lower(country_code) else country_code end,
       spend_dkk,
       (spend_dkk * impressions_per_dkk
          * (0.8 + pg_temp.rnd('im' || week_start || channel || country_code) * 0.4))::int,
       (spend_dkk * impressions_per_dkk * ctr
          * (0.7 + pg_temp.rnd('cl' || week_start || channel || country_code) * 0.6))::int
from spend
cross join params p
-- the week 2024-12-30 starts before the data does; leave it out so no 2024
-- month shows up in the reports
where spend_dkk > 0
  and week_start >= p.start_on;

commit;

select 'raw_support_tickets' as table_name, count(*) as row_count from raw.raw_support_tickets
union all
select 'raw_marketing_spend', count(*) from raw.raw_marketing_spend;
