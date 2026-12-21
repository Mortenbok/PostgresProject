{% docs account_owner %}
Sales rep who owns the account: the rep the CRM assigned the person's primary
lead to when it came in (falling back to the rep on its earliest opportunity).
Every lead has an owner, also before it becomes an opportunity. Null only for
customers who did not come in via a lead. Members of `sales_rep` see only rows
where this is them (seeds/owner_access.csv).
{% enddocs %}
