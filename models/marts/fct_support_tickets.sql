-- depends_on: {{ ref('region_access') }} {{ ref('owner_access') }}  (used by the secure_mart post-hook)
-- One row per service desk ticket, with the customer's country and account
-- owner (for row-level security) and resolution time.
select
    t.ticket_id,
    t.customer_id,
    t.order_id,
    c.country_code,
    ao.account_owner,
    t.opened_at,
    t.opened_at::date                                                    as opened_on,
    t.closed_at,
    t.closed_at is null                                                  as is_open,
    round((extract(epoch from t.closed_at - t.opened_at) / 3600)::numeric, 1)  as resolution_hours,
    t.channel,
    t.category,
    t.priority,
    t.agent,
    t.satisfaction_score,
    t.subject
from {{ ref('stg_support_tickets') }} as t
join {{ ref('stg_customers') }} as c
    on c.customer_id = t.customer_id
left join {{ ref('int_account_owners') }} as ao
    on ao.customer_id = t.customer_id
   and ao.is_primary_lead
