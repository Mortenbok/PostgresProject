-- Run in the `development` database AS development_user (so raw_reader's
-- default privileges apply). Generates the whole raw layer: shop data
-- (products, customers, orders, order items) and CRM data (leads,
-- opportunities) from 2025-01-01 up to end_date (default: today).
-- Deterministic: the same end_date always gives the same data. Safe to
-- re-run (truncates first).
--
--   psql -U development_user -d development -f setup/03_sample_data.sql
--   psql ... -v end_date=2026-12-21 -f setup/03_sample_data.sql
--
-- What's in it (roughly, for a full two years):
--   ~3,000 customers in 13 countries, ~30% of them existing customers from
--     2023-2024 (they have no CRM lead: the CRM starts in 2025); new markets
--     launch during the period (FI, IS, BE in 2025; AT, ES, IT in 2026),
--     signups grow ~70% over time.
--   ~33,000 orders (~70,000 order lines): one-time, occasional, regular and
--     loyal buyers, churn,
--     seasonality (Christmas, Black Friday week, January and summer sales),
--     weekend peaks, returns and cancellations, recent orders still shipped.
--   63 products in 6 categories; Home launches Sep 2025, Outdoor Mar 2026,
--     plus a few later product launches. Prices rose 8% on some products on
--     2026-02-01; campaign and coupon discounts show in unit prices.
--   ~6,500 leads: ~80% of new customers came in via a lead, duplicate leads,
--     prospects with age-dependent status, trade-show spikes, a channel mix
--     that shifts towards paid social in 2026 and new 2026 sources.
--   ~4,300 opportunities: a won deal per converted lead, upsells, prospect
--     pipeline with open stages for future close dates, 10 sales reps by region.
--
-- Stitching stays deliberately "realistic", as the dbt models expect: leads
-- are NOT linked to customers by id, only by email (with messy casing and
-- whitespace); opportunities reference lead_id only; free-text fields (lead
-- source, status, stage, country) are sometimes entered sloppily.
\set ON_ERROR_STOP on
\encoding UTF8

\if :{?end_date}
\else
    select current_date::text as end_date \gset
\endif
\echo Generating sample data for 2025-01-01 .. :end_date

create table if not exists raw.raw_products (
    id integer, name text, category text, price_dkk integer
);
create table if not exists raw.raw_customers (
    id integer, first_name text, last_name text, email text, country_code text, created_at date
);
create table if not exists raw.raw_orders (
    id integer, customer_id integer, ordered_at date, status text
);
create table if not exists raw.raw_order_items (
    id integer, order_id integer, product_id integer, quantity integer, unit_price_dkk integer
);
create table if not exists raw.raw_leads (
    id integer, first_name text, last_name text, email text, country_code text,
    lead_source text, status text, created_at date, converted_at date
);
create table if not exists raw.raw_opportunities (
    id integer, lead_id integer, name text, stage text, amount_dkk integer,
    owner text, created_at date, close_date date
);

begin;

truncate raw.raw_products, raw.raw_customers, raw.raw_orders, raw.raw_order_items,
         raw.raw_leads, raw.raw_opportunities;

create temp table params as
select date '2025-01-01' as start_on, :'end_date'::date as end_on;

-- ===========================================================================
-- Helpers
-- ===========================================================================

-- Deterministic pseudo-random number in [0, 1) from a text seed.
create function pg_temp.rnd(seed text) returns double precision
language sql immutable as
$$ select ('x' || substr(md5(seed), 1, 8))::bit(32)::bigint / 4294967296.0 $$;

-- Pick an element of an array deterministically (repeat elements to weight).
create function pg_temp.pick(arr text[], seed text) returns text
language sql immutable as
$$ select arr[1 + floor(pg_temp.rnd(seed) * array_length(arr, 1))::int] $$;

-- Whole number in [lo, hi] in steps of `step`.
create function pg_temp.between_steps(lo int, hi int, step int, seed text) returns int
language sql immutable as
$$ select lo + floor(pg_temp.rnd(seed) * ((hi - lo) / step + 1))::int * step $$;

-- Friday after the 4th Thursday of November.
create function pg_temp.black_friday(y int) returns date
language sql immutable as
$$ select make_date(y, 11, 1) + ((4 - extract(isodow from make_date(y, 11, 1))::int + 7) % 7) + 22 $$;

-- Name -> email-safe ASCII (Søren -> Soren, de Jong -> deJong).
create function pg_temp.ascii_name(s text) returns text
language sql immutable as
$$ select replace(translate(s, 'æøåäöüéèêëáíóúñçðþÆØÅÄÖÜÉÓÍÁÚÐÞ',
                               'aoaaoueeeeaiouncdtAOAAOUEOIAUDT'), ' ', '') $$;

-- Open opportunity stage from how far it has progressed towards its close date.
create function pg_temp.open_stage(created date, closes date, today date) returns text
language sql immutable as
$$ select case when (today - created)::float / greatest(1, closes - created) < 0.34 then 'Prospecting'
               when (today - created)::float / greatest(1, closes - created) < 0.67 then 'Proposal'
               else 'Negotiation' end $$;

-- ===========================================================================
-- Calendars: a weight per day for signups, orders and leads (growth trend,
-- month seasonality, weekdays, campaigns). draw() picks a day in [lo, hi]
-- with probability proportional to its weight.
-- ===========================================================================
create temp table days as
with d as (
    select g::date as day, p.start_on, p.end_on
    from params p, generate_series(p.start_on, p.end_on, interval '1 day') g
),
w as (
    select k.kind, d.day,
           (1 + 0.7 * (d.day - d.start_on) / 730.0)                                  -- growth
         * (case k.kind
                when 'order'  then array[1.05, 0.80, 0.90, 0.95, 1.00, 0.95, 0.85, 0.90, 1.00, 1.05, 1.40, 1.70]
                when 'signup' then array[1.20, 0.90, 0.95, 1.00, 1.00, 0.90, 0.75, 0.90, 1.05, 1.05, 1.35, 1.30]
                else               array[1.10, 1.05, 1.20, 1.05, 1.00, 0.85, 0.60, 0.85, 1.20, 1.15, 1.05, 0.70]
            end)[extract(month from d.day)::int]
         * case when k.kind = 'lead'  and extract(isodow from d.day) in (6, 7) then 0.40
                when k.kind <> 'lead' and extract(isodow from d.day) in (6, 7) then 1.20
                when k.kind = 'order' and extract(isodow from d.day) = 1      then 1.10
                else 1 end
         * case when d.day between pg_temp.black_friday(extract(year from d.day)::int) - 3
                               and pg_temp.black_friday(extract(year from d.day)::int) + 3
                then case k.kind when 'order' then 2.6 when 'signup' then 1.8 else 1 end
                else 1 end
         * case when k.kind = 'order' and to_char(d.day, 'MM-DD') between '01-02' and '01-15' then 1.30
                when k.kind = 'order' and to_char(d.day, 'MM-DD') between '07-01' and '07-21' then 1.25
                when to_char(d.day, 'MM-DD') between '12-24' and '12-26' then 0.30
                else 1 end
           as w
    from d cross join (values ('order'), ('signup'), ('lead')) k(kind)
)
select kind, day, w,
       sum(w) over (partition by kind order by day) - w as cum_lo,
       sum(w) over (partition by kind order by day)     as cum_hi
from w;
create unique index on days (kind, day);
create index on days (kind, cum_hi);

create function pg_temp.draw(k text, lo date, hi date, u double precision) returns date
language sql stable as
$$
    with b as (
        select (select cum_lo from days where kind = k
                 and day = least(greatest(lo, (select start_on from params)), (select end_on from params))) as a,
               (select cum_hi from days where kind = k
                 and day = least(greatest(hi, lo), (select end_on from params))) as z
    )
    select day from days, b
    where kind = k and cum_hi > b.a + u * (b.z - b.a)
    order by cum_hi
    limit 1
$$;

-- ===========================================================================
-- Countries (share = steady-state share of customers; launch = market start)
-- ===========================================================================
create temp table countries (
    code text, region text, share numeric, launch date, first_names text[], last_names text[]
);
insert into countries values
('DK', 'nordics', 22, '2025-01-01',
 array['Mikkel','Oliver','Victor','Lars','Emma','Ida','Freja','Clara','Noah','William','Mathilde','Søren','Anne','Kasper','Line'],
 array['Jensen','Hansen','Nielsen','Pedersen','Andersen','Christensen','Larsen','Sørensen','Rasmussen','Jørgensen','Madsen','Kristensen']),
('SE', 'nordics', 12, '2025-01-01',
 array['Erik','Lars','Karl','Johan','Anna','Maria','Elsa','Astrid','Linnea','Oskar','Axel','Maja','Ebba'],
 array['Johansson','Andersson','Karlsson','Nilsson','Eriksson','Larsson','Olsson','Persson','Svensson','Lindqvist','Berg']),
('NO', 'nordics', 10, '2025-01-01',
 array['Ola','Kari','Jonas','Ingrid','Sindre','Nora','Emil','Thea','Henrik','Sofie','Magnus','Ingeborg'],
 array['Hansen','Johansen','Olsen','Larsen','Andersen','Berg','Haugen','Bakke','Solberg','Dahl','Lie']),
('FI', 'nordics', 6, '2025-03-01',
 array['Mikko','Juha','Aino','Eino','Helmi','Leevi','Venla','Onni','Elina','Ville'],
 array['Korhonen','Virtanen','Mäkinen','Nieminen','Mäkelä','Hämäläinen','Laine','Heikkinen','Koskinen']),
('IS', 'nordics', 2, '2025-06-01',
 array['Jón','Guðrún','Sigurður','Anna','Gunnar','Kristín','Ólafur','Helga','Einar'],
 array['Jónsson','Sigurðsson','Guðmundsdóttir','Ólafsson','Einarsdóttir','Magnússon','Stefánsson']),
('DE', 'europe', 14, '2025-01-01',
 array['Lukas','Leon','Felix','Paul','Lena','Hannah','Mia','Sophie','Jonas','Laura','Max','Anna'],
 array['Müller','Schmidt','Schneider','Fischer','Weber','Meyer','Wagner','Becker','Schulz','Hoffmann','Koch']),
('NL', 'europe', 8, '2025-01-01',
 array['Daan','Sem','Lucas','Emma','Julia','Tess','Sophie','Levi','Milan','Anna','Lotte'],
 array['de Jong','Jansen','de Vries','van den Berg','Bakker','Visser','Smit','Meijer','de Boer','Mulder']),
('FR', 'europe', 7, '2025-01-01',
 array['Lucas','Hugo','Louis','Jules','Emma','Léa','Chloé','Manon','Camille','Gabriel','Inès'],
 array['Martin','Bernard','Dubois','Thomas','Robert','Richard','Petit','Durand','Leroy','Moreau','Lefèvre']),
('BE', 'europe', 4, '2025-09-01',
 array['Lucas','Louis','Noah','Emma','Olivia','Louise','Arthur','Elise','Jules','Marie'],
 array['Peeters','Janssens','Maes','Jacobs','Mertens','Willems','Claes','Goossens','Wouters','Dubois']),
('AT', 'europe', 3, '2026-02-01',
 array['Lukas','Tobias','Jakob','Anna','Lena','Sarah','Elias','Laura','Felix','Katharina'],
 array['Gruber','Huber','Bauer','Wagner','Müller','Pichler','Steiner','Moser','Mayer','Hofer']),
('ES', 'europe', 4, '2026-03-01',
 array['Hugo','Martín','Lucas','Lucía','Sofía','María','Pablo','Daniel','Carmen','Alba','Javier'],
 array['García','Fernández','González','Rodríguez','López','Martínez','Sánchez','Pérez','Gómez','Ruiz']),
('IT', 'europe', 4, '2026-04-15',
 array['Leonardo','Francesco','Alessandro','Sofia','Giulia','Aurora','Lorenzo','Matteo','Chiara','Martina','Marco'],
 array['Rossi','Russo','Ferrari','Esposito','Bianchi','Romano','Colombo','Ricci','Marino','Greco']),
('US', 'us', 4, '2025-01-01',
 array['James','Michael','Emily','Olivia','Ethan','Ava','Daniel','Madison','Noah','Sophia','Jacob'],
 array['Smith','Johnson','Williams','Brown','Jones','Miller','Davis','Wilson','Anderson','Taylor']);

-- Weighted pick ranges: share scaled by how much of the period the market is open.
create temp table country_pick as
with w as (
    select c.*, c.share * (p.end_on - greatest(p.start_on, c.launch))::numeric
                        / (p.end_on - p.start_on) as w
    from countries c, params p
    where c.launch < p.end_on
)
select code, region, launch, first_names, last_names,
       sum(w) over (order by code) / sum(w) over () as hi
from w;

-- ===========================================================================
-- Products
-- ===========================================================================
create temp table products (
    id int, name text, category text, price_dkk int, launch date, price_rise boolean
);
insert into products values
-- the original catalogue (ids 1-15 unchanged)
( 1, 'Coffee Mug',         'Kitchen',   79, '2025-01-01', true ),
( 2, 'Chef Knife',         'Kitchen',  449, '2025-01-01', false),
( 3, 'Cutting Board',      'Kitchen',  199, '2025-01-01', true ),
( 4, 'French Press',       'Kitchen',  349, '2025-01-01', false),
( 5, 'Desk Lamp',          'Office',   299, '2025-01-01', true ),
( 6, 'Notebook A5',        'Office',    49, '2025-01-01', false),
( 7, 'Ergonomic Chair',    'Office',  2499, '2025-01-01', true ),
( 8, 'Monitor Stand',      'Office',   399, '2025-01-01', false),
( 9, 'Yoga Mat',           'Sport',    249, '2025-01-01', true ),
(10, 'Water Bottle',       'Sport',    129, '2025-01-01', false),
(11, 'Running Socks',      'Sport',     89, '2025-01-01', false),
(12, 'Dumbbell Set',       'Sport',    899, '2025-01-01', true ),
(13, 'Board Game',         'Toys',     299, '2025-01-01', false),
(14, 'Puzzle 1000',        'Toys',     149, '2025-01-01', true ),
(15, 'Building Blocks',    'Toys',     599, '2025-01-01', false),
-- Kitchen
(16, 'Espresso Cups Set',  'Kitchen',  199, '2025-01-01', false),
(17, 'Cast Iron Pan',      'Kitchen',  599, '2025-01-01', true ),
(18, 'Salad Bowl',         'Kitchen',  249, '2025-01-01', false),
(19, 'Spice Rack',         'Kitchen',  179, '2025-01-01', false),
(20, 'Knife Block',        'Kitchen',  899, '2025-09-01', false),
(21, 'Kitchen Scale',      'Kitchen',  229, '2025-01-01', true ),
(22, 'Tea Kettle',         'Kitchen',  449, '2025-01-01', false),
(23, 'Oven Mitts',         'Kitchen',   99, '2025-01-01', false),
-- Office
(24, 'Fountain Pen',       'Office',   349, '2025-01-01', false),
(25, 'Desk Organizer',     'Office',   199, '2025-01-01', true ),
(26, 'Laptop Sleeve',      'Office',   299, '2025-01-01', false),
(27, 'Standing Desk Mat',  'Office',   449, '2026-09-01', false),
(28, 'Wireless Mouse',     'Office',   249, '2025-01-01', true ),
(29, 'Planner 2026',       'Office',   129, '2025-09-01', false),
(30, 'Whiteboard',         'Office',   399, '2025-01-01', false),
(31, 'Headphone Stand',    'Office',   179, '2025-01-01', false),
-- Sport
(32, 'Foam Roller',        'Sport',    199, '2025-01-01', false),
(33, 'Resistance Bands',   'Sport',    149, '2025-01-01', true ),
(34, 'Kettlebell 12kg',    'Sport',    549, '2026-09-01', false),
(35, 'Jump Rope',          'Sport',     99, '2025-01-01', false),
(36, 'Gym Bag',            'Sport',    399, '2025-01-01', true ),
(37, 'Running Belt',       'Sport',    179, '2025-01-01', false),
(38, 'Tennis Balls 3-pack','Sport',     79, '2025-01-01', false),
(39, 'Pull-up Bar',        'Sport',    349, '2025-01-01', false),
-- Toys
(40, 'Wooden Train Set',   'Toys',     499, '2025-01-01', true ),
(41, 'Plush Bear',         'Toys',     199, '2025-01-01', false),
(42, 'Kids Paint Set',     'Toys',     149, '2025-01-01', false),
(43, 'Kite',               'Toys',     229, '2025-01-01', false),
(44, 'Card Game',          'Toys',      99, '2025-01-01', false),
(45, 'Marble Run',         'Toys',     449, '2025-01-01', true ),
(46, 'Science Kit',        'Toys',     349, '2025-01-01', false),
(47, 'Toy Kitchen',        'Toys',    1299, '2025-09-01', false),
-- Home (category launches Sep 2025)
(48, 'Scented Candle',     'Home',     129, '2025-09-01', false),
(49, 'Throw Blanket',      'Home',     449, '2025-09-01', false),
(50, 'Table Lamp',         'Home',     699, '2025-09-01', false),
(51, 'Picture Frame',      'Home',     149, '2025-09-01', false),
(52, 'Plant Pot',          'Home',     199, '2025-09-01', false),
(53, 'Cushion Cover',      'Home',     179, '2025-09-01', false),
(54, 'Wall Clock',         'Home',     349, '2026-03-01', false),
(55, 'Bath Towel Set',     'Home',     399, '2025-09-01', false),
-- Outdoor (category launches Mar 2026)
(56, 'Camping Lantern',    'Outdoor',  299, '2026-03-01', false),
(57, 'Picnic Blanket',     'Outdoor',  349, '2026-03-01', false),
(58, 'Thermos 1L',         'Outdoor',  249, '2026-03-01', false),
(59, 'Hammock',            'Outdoor',  599, '2026-03-01', false),
(60, 'Folding Chair',      'Outdoor',  449, '2026-03-01', false),
(61, 'Grill Tool Set',     'Outdoor',  399, '2026-03-01', false),
(62, 'Rain Poncho',        'Outdoor',  149, '2026-03-01', false),
(63, 'Insulated Cooler',   'Outdoor',  799, '2026-09-01', false);

insert into raw.raw_products
select id, name, category, price_dkk
from products, params
where launch <= end_on;

-- Popularity: cheaper products sell more often, plus some random spread.
create temp table product_weight as
select pr.*,
       (0.4 + pg_temp.rnd('pop' || pr.id))
     * case when price_dkk < 150 then 3.0 when price_dkk < 400 then 2.0
            when price_dkk < 1000 then 1.2 else 0.5 end as pop
from products pr;

-- Category seasonality by month.
create temp table category_season (category text, f numeric[]);
insert into category_season values
('Kitchen', array[1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.1, 1.4, 1.4]),
('Office',  array[1.4, 1.1, 1.0, 1.0, 0.9, 0.8, 0.6, 1.5, 1.5, 1.0, 1.0, 0.8]),
('Sport',   array[1.8, 1.3, 1.2, 1.2, 1.2, 1.0, 0.9, 1.0, 1.1, 1.0, 0.9, 0.7]),
('Toys',    array[0.8, 0.7, 0.7, 0.8, 0.8, 0.8, 0.9, 0.8, 0.8, 1.0, 1.8, 2.8]),
('Home',    array[1.0, 0.9, 0.9, 1.0, 1.0, 0.9, 0.8, 0.9, 1.0, 1.5, 1.5, 1.5]),
('Outdoor', array[0.3, 0.3, 0.8, 1.3, 2.2, 2.2, 2.2, 2.2, 1.3, 0.8, 0.3, 0.3]);

-- Pick ranges per (catalogue epoch, month): only products launched by the epoch.
create temp table epochs as
select distinct launch as epoch from products
union select start_on from params;

create temp table product_pick as
with w as (
    select e.epoch, m.month, pw.id as product_id, pw.pop * cs.f[m.month] as w
    from epochs e
    cross join generate_series(1, 12) m(month)
    join product_weight pw on pw.launch <= e.epoch
    join category_season cs on cs.category = pw.category
)
select epoch, month, product_id,
       sum(w) over (partition by epoch, month order by product_id)
     / sum(w) over (partition by epoch, month) as hi
from w;
create index on product_pick (epoch, month, hi);

-- ===========================================================================
-- Customers
-- ===========================================================================
create temp table cust as
with base as (
    select g as id, c.code, c.region, c.launch,
           pg_temp.pick(c.first_names, 'fn' || g) as first_name,
           pg_temp.pick(c.last_names,  'ln' || g) as last_name,
           ex.is_existing,
           -- existing customers signed up in 2023-2024; new ones during the period
           case when ex.is_existing
                then date '2023-01-01' + floor(pg_temp.rnd('exday' || g) * 730)::int
                else pg_temp.draw('signup', greatest(p.start_on, c.launch), p.end_on, pg_temp.rnd('su' || g))
           end as created_at,
           case when pg_temp.rnd('seg' || g) < 0.35 then 'one_time'
                when pg_temp.rnd('seg' || g) < 0.75 then 'occasional'
                when pg_temp.rnd('seg' || g) < 0.95 then 'regular'
                else 'loyal' end as segment,
           p.end_on
    from generate_series(1, 3000) g
    cross join params p
    cross join lateral (
        select * from country_pick cp
        where cp.hi > pg_temp.rnd('cc' || g)
        order by cp.hi limit 1
    ) c
    -- ~30% of customers in the original markets were already customers
    -- before 2025, so the shop has a customer base from day one.
    cross join lateral (
        select c.launch = p.start_on and pg_temp.rnd('ex' || g) < 0.30 as is_existing
    ) ex
),
dated as (
    select b.*, greatest(b.created_at, (select start_on from params)) as orders_from
    from base b
),
life as (
    select b.*,
           case when b.segment <> 'one_time' and pg_temp.rnd('churn' || b.id) < 0.30
                then b.orders_from + floor(pg_temp.rnd('churnday' || b.id) * (b.end_on - b.orders_from))::int
                else b.end_on end as active_until,
           case b.segment
                when 'occasional' then 5  + 8  * pg_temp.rnd('rate' || b.id)
                when 'regular'    then 15 + 22 * pg_temp.rnd('rate' || b.id)
                when 'loyal'      then 45 + 45 * pg_temp.rnd('rate' || b.id)
                else 0 end as orders_per_year
    from dated b
)
select l.*,
       case when pg_temp.rnd('never' || l.id) < 0.08 then 0          -- signed up, never bought
            when l.segment = 'one_time' then 1
            else greatest(1, round(l.orders_per_year * (l.active_until - l.orders_from) / 365.0))::int
       end as n_orders,
       pg_temp.ascii_name(l.first_name) || '.' || pg_temp.ascii_name(l.last_name) || l.id
         || '@' || pg_temp.pick(array['example.com', 'example.com', 'example.net'], 'dom' || l.id) as email
from life l;

insert into raw.raw_customers
select id, first_name, last_name,
       -- ~5% of signups typed their email in capitals
       case when pg_temp.rnd('caps' || id) < 0.05 then upper(email) else email end,
       code,
       created_at
from cust;

-- ===========================================================================
-- Orders
-- ===========================================================================
create temp table ord as
select o.*,
       (select max(e.epoch) from epochs e where e.epoch <= o.ordered_at) as epoch
from (
    select c.id as customer_id,
           c.id || '-' || k as okey,
           -- new customers usually order within three weeks of signing up
           case when k = 1 and not c.is_existing
                then least(c.end_on, c.created_at + floor(power(pg_temp.rnd('first' || c.id), 2) * 21)::int)
                else pg_temp.draw('order', c.orders_from, c.active_until, pg_temp.rnd('od' || c.id || '-' || k))
           end as ordered_at
    from cust c
    cross join lateral generate_series(1, c.n_orders) k
) o;

create temp table ord_final as
select row_number() over (order by o.ordered_at, o.okey)::int as order_id,
       o.*,
       case when s.r < 0.03 then 'cancelled'
            when o.ordered_at > p.end_on - 4 then 'shipped'
            when o.ordered_at <= p.end_on - 10
             and s.r < 0.03 + case when extract(month from o.ordered_at) in (12, 1) then 0.07 else 0.045 end
                 then 'returned'
            when s.r > 0.993 then 'shipped'                                -- stuck in transit
            else 'completed' end as status,
       pg_temp.rnd('coupon' || o.okey) < 0.06 as has_coupon
from ord o
cross join params p
cross join lateral (select pg_temp.rnd('status' || o.okey) as r) s;

insert into raw.raw_orders
select order_id, customer_id, ordered_at,
       -- a few statuses come in with odd casing
       case when pg_temp.rnd('stcase' || okey) < 0.03 then initcap(status)
            when pg_temp.rnd('stcase' || okey) < 0.04 then upper(status)
            else status end
from ord_final;

-- ===========================================================================
-- Order items
-- ===========================================================================
create temp table lines as
select o.order_id, o.okey, o.ordered_at, o.has_coupon, pick.product_id,
       case when q.r < 0.78 then 1 when q.r < 0.92 then 2 when q.r < 0.97 then 3
            else 4 + floor(pg_temp.rnd('q2' || o.okey || '-' || l) * 3)::int end as quantity
from ord_final o
cross join lateral generate_series(1,
    case when pg_temp.rnd('nl' || o.okey) < 0.40 then 1
         when pg_temp.rnd('nl' || o.okey) < 0.68 then 2
         when pg_temp.rnd('nl' || o.okey) < 0.83 then 3
         when pg_temp.rnd('nl' || o.okey) < 0.92 then 4
         when pg_temp.rnd('nl' || o.okey) < 0.97 then 5
         else 6 end) l
cross join lateral (select pg_temp.rnd('q' || o.okey || '-' || l) as r) q
cross join lateral (
    select pp.product_id from product_pick pp
    where pp.epoch = o.epoch
      and pp.month = extract(month from o.ordered_at)::int
      and pp.hi > pg_temp.rnd('pp' || o.okey || '-' || l)
    order by pp.hi limit 1
) pick;

insert into raw.raw_order_items
select row_number() over (order by li.order_id, li.product_id)::int,
       li.order_id,
       li.product_id,
       -- cheap items are often bought several at a time
       li.quantity + case when pr.price_dkk < 150 and pg_temp.rnd('bulk' || li.okey || pr.id) < 0.25
                          then 1 + floor(pg_temp.rnd('bulkn' || li.okey || pr.id) * 3)::int else 0 end,
       round(
           case when pr.price_rise and li.ordered_at < date '2026-02-01'
                then pr.price_dkk / 1.08 else pr.price_dkk end
         * (1 - greatest(
               case when li.ordered_at between pg_temp.black_friday(extract(year from li.ordered_at)::int) - 3
                                            and pg_temp.black_friday(extract(year from li.ordered_at)::int) + 3
                    then 0.20 else 0 end,
               case when to_char(li.ordered_at, 'MM-DD') between '01-02' and '01-15'
                     and pr.category in ('Kitchen', 'Home') then 0.15 else 0 end,
               case when to_char(li.ordered_at, 'MM-DD') between '07-01' and '07-21'
                     and pr.category in ('Office', 'Toys') then 0.15 else 0 end,
               case when li.has_coupon then 0.10 else 0 end))
       )::int
from (
    select order_id, okey, ordered_at, has_coupon, product_id, sum(quantity)::int as quantity
    from lines
    group by order_id, okey, ordered_at, has_coupon, product_id
) li
join products pr on pr.id = li.product_id;

-- ===========================================================================
-- Leads
-- ===========================================================================
create function pg_temp.lead_source(d date, seed text) returns text
language sql immutable as
$$
    select case when d < date '2026-01-01'
        then pg_temp.pick(array['Web','Web','Web','Web','Web','Web','Referral','Referral','Referral',
                                'Paid Social','Paid Social','Paid Social','Trade Show','Trade Show',
                                'Outbound','Outbound','Outbound','Newsletter','Newsletter','Newsletter'], seed)
        else pg_temp.pick(array['Web','Web','Web','Web','Web','Referral','Referral','Referral',
                                'Paid Social','Paid Social','Paid Social','Paid Social','Paid Social',
                                'Trade Show','Trade Show','Outbound','Outbound','Newsletter','Newsletter',
                                'Newsletter','Partner','Webinar'], seed)
    end
$$;

create temp table trade_shows (held_on date);
insert into trade_shows values
('2025-03-12'), ('2025-05-20'), ('2025-09-17'), ('2025-11-05'),
('2026-03-11'), ('2026-05-19'), ('2026-09-16'), ('2026-11-04');

create temp table tmp_leads (
    lead_key     text,
    kind         text,      -- converted | duplicate | prospect
    first_name   text,
    last_name    text,
    email        text,      -- as entered (messy)
    country_code text,      -- clean
    region       text,
    lead_source  text,      -- clean
    status       text,      -- clean
    created_at   date,
    converted_at date
);

-- ~80% of customers came in through a lead, 5-80 days before signing up.
insert into tmp_leads
select 'c' || c.id, 'converted', c.first_name, c.last_name,
       case when pg_temp.rnd('em' || c.id) < 0.15 then upper(c.email)
            when pg_temp.rnd('em' || c.id) < 0.30 then lower(c.email)
            when pg_temp.rnd('em' || c.id) < 0.38 then ' ' || lower(c.email) || ' '
            else c.email end,
       c.code, c.region,
       pg_temp.lead_source(x.lead_on, 'src' || c.id),
       'Converted', x.lead_on, c.created_at
from cust c
cross join lateral (select c.created_at - (5 + floor(pg_temp.rnd('lag' || c.id) * 75))::int as lead_on) x
where not c.is_existing                 -- the CRM starts in 2025; older customers have no lead
  and x.lead_on >= (select start_on from params)
  and pg_temp.rnd('conv' || c.id) < 0.8;

-- Some converted people filled in a form again later -> duplicate lead.
insert into tmp_leads
select 'd' || c.id, 'duplicate', c.first_name, c.last_name, upper(c.email),
       c.code, c.region,
       case when x.lead_on < date '2026-01-01'
            then pg_temp.pick(array['Web', 'Web', 'Newsletter'], 'dsrc' || c.id)
            else pg_temp.pick(array['Web', 'Web', 'Newsletter', 'Webinar'], 'dsrc' || c.id) end,
       pg_temp.pick(array['New', 'New', 'Working'], 'dst' || c.id),
       x.lead_on, null
from cust c
cross join params p
cross join lateral (select c.created_at + (10 + floor(pg_temp.rnd('dupday' || c.id) * 110))::int as lead_on) x
where not c.is_existing
  and c.created_at - (5 + floor(pg_temp.rnd('lag' || c.id) * 75))::int >= p.start_on   -- had a converted lead
  and pg_temp.rnd('conv' || c.id) < 0.8
  and pg_temp.rnd('dup' || c.id) < 0.15
  and x.lead_on <= p.end_on;

-- Prospects that never became customers. Interest in a market starts up to
-- 60 days before it launches. Trade-show leads cluster on show dates.
insert into tmp_leads
select 'p' || g, 'prospect', fn, ln,
       lower(pg_temp.ascii_name(fn)) || '.' || lower(pg_temp.ascii_name(ln)) || '.p' || g || '@example.org',
       c.code, c.region, src.v,
       -- status depends on how long the lead has been around
       case when age.days < 14 then
                case when pg_temp.rnd('pst' || g) < 0.70 then 'New' else 'Working' end
            when age.days < 60 then
                case when pg_temp.rnd('pst' || g) < 0.20 then 'New'
                     when pg_temp.rnd('pst' || g) < 0.65 then 'Working'
                     when pg_temp.rnd('pst' || g) < 0.85 then 'Qualified'
                     else 'Disqualified' end
            else
                case when pg_temp.rnd('pst' || g) < 0.05 then 'New'
                     when pg_temp.rnd('pst' || g) < 0.20 then 'Working'
                     when pg_temp.rnd('pst' || g) < 0.55 then 'Qualified'
                     else 'Disqualified' end
       end,
       d.created_at, null
from generate_series(1, 4500) g
cross join params p
cross join lateral (
    select * from country_pick cp
    where cp.hi > pg_temp.rnd('pcc' || g)
    order by cp.hi limit 1
) c
cross join lateral (
    select pg_temp.pick(c.first_names, 'pfn' || g) as fn,
           pg_temp.pick(c.last_names,  'pln' || g) as ln,
           pg_temp.draw('lead', greatest(p.start_on, c.launch - 60), p.end_on, pg_temp.rnd('pday' || g)) as drawn_on
) n
cross join lateral (select pg_temp.lead_source(n.drawn_on, 'psrc' || g) as v) src
cross join lateral (
    select case when src.v = 'Trade Show'
                then least(p.end_on,
                           coalesce((select max(t.held_on) from trade_shows t where t.held_on <= n.drawn_on),
                                    (select min(t.held_on) from trade_shows t))
                           + floor(pg_temp.rnd('tsday' || g) * 4)::int)
                else n.drawn_on end as created_at
) d
cross join lateral (select p.end_on - d.created_at as days) age;

create temp table lead_ids as
select row_number() over (order by created_at, lead_key)::int as lead_id, *
from tmp_leads;

insert into raw.raw_leads
select lead_id, first_name, last_name, email,
       case when pg_temp.rnd('lcc' || lead_key) < 0.15 then lower(country_code)
            when pg_temp.rnd('lcc' || lead_key) < 0.20 then country_code || ' '
            else country_code end,
       case when pg_temp.rnd('lsrc' || lead_key) < 0.04 then lower(replace(lead_source, ' ', '-'))
            when pg_temp.rnd('lsrc' || lead_key) < 0.07 then upper(lead_source)
            when pg_temp.rnd('lsrc' || lead_key) < 0.10 then ' ' || lead_source || ' '
            else lead_source end,
       case when pg_temp.rnd('lst' || lead_key) < 0.05 then lower(status)
            when pg_temp.rnd('lst' || lead_key) < 0.07 then upper(status) || ' '
            else status end,
       created_at, converted_at
from lead_ids;

-- ===========================================================================
-- Opportunities (reference lead_id only)
-- ===========================================================================
create temp table tmp_opps (
    opp_key    text,
    lead_id    int,
    last_name  text,
    region     text,
    stage      text,
    amount     int,
    created_at date,
    close_date date
);

-- Every converted lead had a won deal closing on the day they became a customer.
insert into tmp_opps
select 'w' || l.lead_key, l.lead_id, l.last_name, l.region, 'Closed Won',
       pg_temp.between_steps(1000, 8000, 50, 'wamt' || l.lead_key)
         * case when l.lead_source = 'Trade Show' then 2 else 1 end,
       l.created_at + floor(pg_temp.rnd('oc' || l.lead_key) * (l.converted_at - l.created_at))::int,
       l.converted_at
from lead_ids l
where l.kind = 'converted';

-- ~30% of converted leads later got an upsell opportunity.
insert into tmp_opps
select 'u' || l.lead_key, l.lead_id, l.last_name, l.region,
       case when x.closes > p.end_on then pg_temp.open_stage(x.created, x.closes, p.end_on)
            when pg_temp.rnd('ust' || l.lead_key) < 0.45 then 'Closed Won'
            else 'Closed Lost' end,
       pg_temp.between_steps(2000, 15000, 50, 'uamt' || l.lead_key),
       x.created, x.closes
from lead_ids l
cross join params p
cross join lateral (
    select l.converted_at + (30 + floor(pg_temp.rnd('uday' || l.lead_key) * 120))::int as created
) c
cross join lateral (
    select c.created as created,
           c.created + (14 + floor(pg_temp.rnd('ucl' || l.lead_key) * 31))::int as closes
) x
where l.kind = 'converted'
  and pg_temp.rnd('up' || l.lead_key) < 0.30
  and x.created <= p.end_on;

-- Qualified prospects all get an opportunity; some working / disqualified ones
-- too. Prospects never win (they are not customers); past-due deals are
-- mostly lost, some still open with a slipped close date.
insert into tmp_opps
select 'q' || l.lead_key, l.lead_id, l.last_name, l.region,
       case when l.status = 'Disqualified' then 'Closed Lost'
            when x.closes > p.end_on then pg_temp.open_stage(x.created, x.closes, p.end_on)
            when pg_temp.rnd('slip' || l.lead_key) < 0.25 then
                 pg_temp.pick(array['Prospecting', 'Proposal', 'Proposal', 'Negotiation'], 'slipst' || l.lead_key)
            else 'Closed Lost' end,
       pg_temp.between_steps(600, 6000, 50, 'qamt' || l.lead_key)
         * case when l.lead_source in ('Trade Show', 'Partner') then 2 else 1 end,
       x.created, x.closes
from lead_ids l
cross join params p
cross join lateral (
    select l.created_at + (3 + floor(pg_temp.rnd('qday' || l.lead_key) * 18))::int as created
) c
cross join lateral (
    select c.created as created,
           c.created + (14 + floor(pg_temp.rnd('qcl' || l.lead_key) * 45))::int as closes
) x
where l.kind = 'prospect'
  and x.created <= p.end_on
  and (   l.status = 'Qualified'
       or (l.status = 'Working'      and pg_temp.rnd('wo' || l.lead_key) < 0.30)
       or (l.status = 'Disqualified' and pg_temp.rnd('do' || l.lead_key) < 0.20));

insert into raw.raw_opportunities
select row_number() over (order by o.created_at, o.opp_key)::int,
       o.lead_id,
       o.last_name || ' - '
         || pg_temp.pick(array['Kitchen', 'Office', 'Sport', 'Toys', 'Home', 'Outdoor'], 'cat' || o.opp_key)
         || ' deal',
       -- ~10% of stages are entered sloppily, e.g. 'closed won' or 'Closed-Lost'.
       case when pg_temp.rnd('mess' || o.opp_key) < 0.05 then lower(o.stage)
            when pg_temp.rnd('mess' || o.opp_key) < 0.10 then replace(o.stage, ' ', '-')
            else o.stage end,
       o.amount,
       -- reps cover a region; new reps join in 2026
       case o.region
            when 'nordics' then pg_temp.pick(
                 case when o.created_at < date '2026-01-01'
                      then array['Anne Holm', 'Jonas Berg', 'Sofie Lund', 'Mads Krogh']
                      else array['Anne Holm', 'Jonas Berg', 'Sofie Lund', 'Mads Krogh', 'Mikko Laine'] end,
                 'own' || o.opp_key)
            when 'europe' then pg_temp.pick(
                 case when o.created_at < date '2026-04-01'
                      then array['Lena Fischer', 'Pieter de Vries', 'Camille Moreau']
                      else array['Lena Fischer', 'Pieter de Vries', 'Camille Moreau', 'Marco Bianchi'] end,
                 'own' || o.opp_key)
            else 'Emily Carter' end,
       o.created_at,
       o.close_date
from tmp_opps o;

commit;

analyze raw.raw_products, raw.raw_customers, raw.raw_orders, raw.raw_order_items,
        raw.raw_leads, raw.raw_opportunities;

select (select count(*) from raw.raw_products)      as products,
       (select count(*) from raw.raw_customers)     as customers,
       (select count(*) from raw.raw_orders)        as orders,
       (select count(*) from raw.raw_order_items)   as order_items,
       (select count(*) from raw.raw_leads)         as leads,
       (select count(*) from raw.raw_opportunities) as opportunities;
