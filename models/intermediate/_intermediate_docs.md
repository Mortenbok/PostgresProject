{% docs account_owner %}
Sales rep who owns the account: the owner of the earliest opportunity on the
person's primary lead. Null for customers who did not come in via a lead and
for leads without an opportunity. Members of `sales_rep` see only rows where
this is them (seeds/owner_access.csv).
{% enddocs %}
