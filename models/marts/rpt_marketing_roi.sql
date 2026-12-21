-- depends_on: {{ ref('region_access') }} {{ ref('owner_access') }}  (used by the secure_mart post-hook)
-- Marketing return on spend: campaign spend set against the leads, customers
-- and revenue each channel brought in, per month, channel and country.
-- Spend weeks count in the month they start in; leads, customers and revenue
-- come from rpt_funnel_by_source (month of the person's first lead). The full
-- outer join keeps months with spend but no leads, and leads from free
-- channels without spend.
with spend as (
    select
        date_trunc('month', week_start)::date  as month,
        channel,
        country_code,
        sum(spend_dkk)                         as spend_dkk,
        sum(impressions)                       as impressions,
        sum(clicks)                            as clicks
    from {{ ref('stg_marketing_spend') }}
    group by 1, 2, 3
),

funnel as (
    select
        lead_month                 as month,
        lead_source                as channel,
        country_code,
        sum(leads)                 as leads,
        sum(customers)             as customers,
        sum(customer_revenue_dkk)  as customer_revenue_dkk
    from {{ ref('rpt_funnel_by_source') }}
    group by 1, 2, 3
)

select
    coalesce(s.month, f.month)                       as month,
    coalesce(s.channel, f.channel)                   as channel,
    coalesce(s.country_code, f.country_code)         as country_code,
    coalesce(s.spend_dkk, 0)                         as spend_dkk,
    coalesce(s.impressions, 0)                       as impressions,
    coalesce(s.clicks, 0)                            as clicks,
    coalesce(f.leads, 0)                             as leads,
    coalesce(f.customers, 0)                         as customers,
    coalesce(f.customer_revenue_dkk, 0)              as customer_revenue_dkk,
    round(s.spend_dkk::numeric / nullif(f.leads, 0), 0)                as cost_per_lead_dkk,
    round(s.spend_dkk::numeric / nullif(f.customers, 0), 0)            as cost_per_customer_dkk,
    round(f.customer_revenue_dkk::numeric / nullif(s.spend_dkk, 0), 2) as return_on_spend
from spend as s
full outer join funnel as f
    on  f.month = s.month
    and f.channel = s.channel
    and f.country_code = s.country_code
