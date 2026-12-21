-- "Own accounts" scope per login: which sales reps' rows the login may see.
-- A login is a person (seeds/owner_access.csv); it sees that person's own
-- accounts plus those of everyone below them in the sales organisation
-- (seeds/sales_org.csv). So a sales rep sees their own accounts, a team
-- manager their team's, a director all their managers' teams, and the VP
-- every rep. Read by the row-level security policies (macros/secure_mart.sql)
-- as the querying user, so every access group can select from it.
with recursive tree as (
    select
        o.role_name,
        o.sales_owner  as person,
        0              as depth
    from {{ ref('owner_access') }} as o

    union all

    select
        t.role_name,
        s.person,
        t.depth + 1
    from tree as t
    join {{ ref('sales_org') }} as s
        on s.manager = t.person
    where t.depth < 10  -- guards against a loop in the org chart
)

select distinct
    role_name,
    person  as sales_owner
from tree
