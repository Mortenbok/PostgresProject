select
    lead_id,
    trim(owner)        as lead_owner,
    assigned_at::date  as assigned_on
from {{ source('raw', 'raw_lead_assignments') }}
