-- depends_on: {{ ref('region_access') }} {{ ref('owner_scope') }}  (used by the secure_mart post-hook)
-- Sales performance per sales rep, month and country: leads assigned,
-- opportunities created, deals won and lost (by close month), won amount
-- and win rate, with the rep's team manager and sales director. Restricted:
-- only the rep, the managers above them and data engineers see a rep's rows
-- (var restricted_models + the hierarchical owner scope).
with leads as (
    select
        a.lead_owner                              as sales_owner,
        l.country_code,
        date_trunc('month', l.created_on)::date   as month,
        count(*)                                  as leads_assigned
    from {{ ref('stg_leads') }} as l
    join {{ ref('stg_lead_assignments') }} as a
        on a.lead_id = l.lead_id
    group by 1, 2, 3
),

created as (
    select
        sales_owner,
        country_code,
        date_trunc('month', created_on)::date     as month,
        count(*)                                  as opportunities_created,
        sum(amount_dkk)                           as pipeline_created_dkk
    from {{ ref('fct_opportunities') }}
    group by 1, 2, 3
),

closed as (
    select
        sales_owner,
        country_code,
        date_trunc('month', close_on)::date       as month,
        count(*) filter (where is_won)            as deals_won,
        count(*) filter (where not is_won)        as deals_lost,
        coalesce(sum(amount_dkk) filter (where is_won), 0)  as won_amount_dkk
    from {{ ref('fct_opportunities') }}
    where is_closed
    group by 1, 2, 3
),

keys as (
    select sales_owner, country_code, month from leads
    union
    select sales_owner, country_code, month from created
    union
    select sales_owner, country_code, month from closed
)

select
    k.month,
    k.sales_owner,
    org.manager                                    as team_manager,
    mgr.manager                                    as sales_director,
    k.country_code,
    coalesce(l.leads_assigned, 0)                  as leads_assigned,
    coalesce(c.opportunities_created, 0)           as opportunities_created,
    coalesce(c.pipeline_created_dkk, 0)            as pipeline_created_dkk,
    coalesce(w.deals_won, 0)                       as deals_won,
    coalesce(w.deals_lost, 0)                      as deals_lost,
    coalesce(w.won_amount_dkk, 0)                  as won_amount_dkk,
    round(w.deals_won::numeric / nullif(w.deals_won + w.deals_lost, 0), 3)  as win_rate
from keys as k
left join leads   as l using (sales_owner, country_code, month)
left join created as c using (sales_owner, country_code, month)
left join closed  as w using (sales_owner, country_code, month)
left join {{ ref('sales_org') }} as org
    on org.person = k.sales_owner
left join {{ ref('sales_org') }} as mgr
    on mgr.person = org.manager
