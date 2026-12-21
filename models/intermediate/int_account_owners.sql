-- Account owner per lead: the sales rep the CRM assigned the lead to when it
-- came in (stg_lead_assignments). Falls back to the rep on the lead's earliest
-- opportunity for a lead without an assignment. A customer's account owner is
-- the owner of their primary lead. Customers who never came in via a lead
-- have no owner. Used for "own accounts" row-level security (group sales_rep).
with first_opportunity as (
    select
        lead_id,
        sales_owner,
        row_number() over (
            partition by lead_id
            order by created_on, opportunity_id
        ) as n
    from {{ ref('stg_opportunities') }}
)

select
    l.lead_id,
    l.customer_id,
    l.is_primary_lead,
    coalesce(a.lead_owner, o.sales_owner)  as account_owner
from {{ ref('int_leads_matched') }} as l
left join {{ ref('stg_lead_assignments') }} as a
    on a.lead_id = l.lead_id
left join first_opportunity as o
    on o.lead_id = l.lead_id
   and o.n = 1
where coalesce(a.lead_owner, o.sales_owner) is not null
