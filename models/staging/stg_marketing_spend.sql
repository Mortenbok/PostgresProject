select
    id                                                        as spend_id,
    week_start,
    -- same cleaning as stg_leads.lead_source, so channels join to lead sources
    lower(regexp_replace(trim(channel), '[\s-]+', '_', 'g'))  as channel,
    upper(trim(country_code))                                 as country_code,
    spend_dkk,
    impressions,
    clicks
from {{ source('raw', 'raw_marketing_spend') }}
