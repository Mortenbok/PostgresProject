select
    id                                                       as ticket_id,
    customer_id,
    order_id,
    opened_at,
    closed_at,
    lower(trim(channel))                                     as channel,
    lower(regexp_replace(trim(category), '\s+', '_', 'g'))   as category,
    lower(trim(priority))                                    as priority,
    trim(agent)                                              as agent,
    satisfaction                                             as satisfaction_score,
    subject
from {{ source('raw', 'raw_support_tickets') }}
