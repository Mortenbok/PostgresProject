-- Account owner per lead: the sales rep on the lead's earliest opportunity.
-- A customer's account owner is the owner of their primary lead. Leads with no
-- opportunity, and customers who never came in via a lead, have no owner.
-- Used for "own accounts" row-level security (group sales_rep).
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
    o.sales_owner  as account_owner
from {{ ref('int_leads_matched') }} as l
join first_opportunity as o
    on o.lead_id = l.lead_id
   and o.n = 1
