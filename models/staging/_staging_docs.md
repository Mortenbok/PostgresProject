{#
  Column descriptions for the staging models.

  Each block is written once and referenced with {{ doc('<name>') }} from the
  staging YAML and from every downstream model (intermediate, marts) that
  passes the column through. Edit the text here, not in the YAML.

  Naming: <staging model>__<column>.
#}

{# ------------------------------------------------------------ stg_customers #}

{% docs stg_customers__customer_id %}
Shop customer id (raw `id`). Primary key of the customer.
{% enddocs %}

{% docs stg_customers__first_name %}
Customer first name, as entered.
{% enddocs %}

{% docs stg_customers__last_name %}
Customer last name, as entered.
{% enddocs %}

{% docs stg_customers__full_name %}
Customer first_name and last_name joined by a space. Null if either part is null.
{% enddocs %}

{% docs stg_customers__email %}
Customer email, lower-cased. Not trimmed in staging, so joins on email should
trim it (int_leads_matched does).
{% enddocs %}

{% docs stg_customers__country_code %}
Customer country as an upper-cased ISO country code, e.g. 'DK'.
{% enddocs %}

{% docs stg_customers__signed_up_on %}
When the customer account was created (raw `created_at`).
{% enddocs %}

{# --------------------------------------------------------------- stg_orders #}

{% docs stg_orders__order_id %}
Shop order id (raw `id`). Primary key of the order.
{% enddocs %}

{% docs stg_orders__customer_id %}
Customer who placed the order.
{% enddocs %}

{% docs stg_orders__ordered_on %}
When the order was placed (raw `ordered_at`).
{% enddocs %}

{% docs stg_orders__status %}
Order status, lower-cased: completed, shipped, cancelled or returned. Which
statuses count as revenue is set by var('revenue_statuses').
{% enddocs %}

{# ---------------------------------------------------------- stg_order_items #}

{% docs stg_order_items__order_item_id %}
Order line id (raw `id`). Primary key of the order line.
{% enddocs %}

{% docs stg_order_items__order_id %}
Order the line belongs to.
{% enddocs %}

{% docs stg_order_items__product_id %}
Product sold on the line.
{% enddocs %}

{% docs stg_order_items__quantity %}
Number of units on the line.
{% enddocs %}

{% docs stg_order_items__unit_price_dkk %}
Price charged per unit at order time, in DKK, numeric(12,2). Can differ from
the product's current list_price_dkk.
{% enddocs %}

{# ------------------------------------------------------------- stg_products #}

{% docs stg_products__product_id %}
Product id (raw `id`). Primary key of the product.
{% enddocs %}

{% docs stg_products__product_name %}
Product display name (raw `name`).
{% enddocs %}

{% docs stg_products__category %}
Product category, as in the source.
{% enddocs %}

{% docs stg_products__list_price_dkk %}
Current list price in DKK, numeric(12,2) (raw `price_dkk`).
{% enddocs %}

{# ---------------------------------------------------------------- stg_leads #}

{% docs stg_leads__lead_id %}
CRM lead id (raw `id`). Primary key of the lead.
{% enddocs %}

{% docs stg_leads__first_name %}
Lead first name, as entered.
{% enddocs %}

{% docs stg_leads__last_name %}
Lead last name, as entered.
{% enddocs %}

{% docs stg_leads__full_name %}
Lead first_name and last_name joined by a space. Null if either part is null.
{% enddocs %}

{% docs stg_leads__email %}
Lead email, trimmed and lower-cased. The key used to match leads to customers.
{% enddocs %}

{% docs stg_leads__country_code %}
Lead country as a trimmed, upper-cased ISO country code.
{% enddocs %}

{% docs stg_leads__lead_source %}
Channel the lead came from: trimmed, lower-cased, with runs of spaces and
hyphens replaced by '_' (e.g. 'Paid Search' -> 'paid_search').
{% enddocs %}

{% docs stg_leads__status %}
Lead status, trimmed and lower-cased: new, working, qualified, disqualified or
converted.
{% enddocs %}

{% docs stg_leads__created_on %}
When the lead was created in the CRM (raw `created_at`).
{% enddocs %}

{% docs stg_leads__converted_on %}
When the lead was converted (raw `converted_at`). Null if not converted.
{% enddocs %}

{# -------------------------------------------------------- stg_opportunities #}

{% docs stg_opportunities__opportunity_id %}
CRM opportunity id (raw `id`). Primary key of the opportunity.
{% enddocs %}

{% docs stg_opportunities__lead_id %}
Lead the opportunity was opened from.
{% enddocs %}

{% docs stg_opportunities__opportunity_name %}
Opportunity name (raw `name`).
{% enddocs %}

{% docs stg_opportunities__stage %}
Sales stage, normalised to snake_case ('Closed Won', 'closed-won' ->
'closed_won'): prospecting, proposal, negotiation, closed_won or closed_lost.
{% enddocs %}

{% docs stg_opportunities__is_closed %}
True when the opportunity stage is closed_won or closed_lost.
{% enddocs %}

{% docs stg_opportunities__is_won %}
True when the opportunity stage is closed_won.
{% enddocs %}

{% docs stg_opportunities__amount_dkk %}
Expected deal value of the opportunity in DKK, numeric(12,2).
{% enddocs %}

{% docs stg_opportunities__sales_owner %}
Sales rep who owns the opportunity (raw `owner`).
{% enddocs %}

{% docs stg_opportunities__created_on %}
When the opportunity was created (raw `created_at`).
{% enddocs %}

{% docs stg_opportunities__close_on %}
Expected or actual close date of the opportunity (raw `close_date`).
{% enddocs %}

{# ---------------------------------------------------------- stg_support_tickets #}

{% docs stg_support_tickets__ticket_id %}
Service desk ticket id (raw `id`). Primary key of the ticket.
{% enddocs %}

{% docs stg_support_tickets__customer_id %}
Customer the ticket is about (shop customer id).
{% enddocs %}

{% docs stg_support_tickets__order_id %}
Order the ticket is about. Null for account questions (address, login, data requests).
{% enddocs %}

{% docs stg_support_tickets__opened_at %}
When the ticket was opened.
{% enddocs %}

{% docs stg_support_tickets__closed_at %}
When the ticket was resolved. Null while the ticket is still open.
{% enddocs %}

{% docs stg_support_tickets__channel %}
How the customer got in touch, lower-cased: email, phone or chat.
{% enddocs %}

{% docs stg_support_tickets__category %}
What the ticket is about, lower-cased with underscores: return, delivery,
product_question, cancellation, payment, complaint, account or other.
{% enddocs %}

{% docs stg_support_tickets__priority %}
Ticket priority, lower-cased: high, normal or low.
{% enddocs %}

{% docs stg_support_tickets__agent %}
Service agent who handled the ticket. Agents work per region (Nordics, Europe, US).
{% enddocs %}

{% docs stg_support_tickets__satisfaction_score %}
Customer satisfaction survey score from 1 (poor) to 5 (great). Null when the
customer did not answer the survey or the ticket is still open.
{% enddocs %}

{% docs stg_support_tickets__subject %}
Ticket subject as typed by the customer or agent. Free text that can contain
the customer's name, so it is personal data: only groups with pii: true may
select it in the marts.
{% enddocs %}

{# ---------------------------------------------------------- stg_marketing_spend #}

{% docs stg_marketing_spend__spend_id %}
Spend line id (raw `id`). Primary key.
{% enddocs %}

{% docs stg_marketing_spend__week_start %}
Monday of the week the spend belongs to.
{% enddocs %}

{% docs stg_marketing_spend__channel %}
Marketing channel, cleaned like stg_leads.lead_source (lower case, underscores):
web, paid_social, newsletter, trade_show, outbound, referral, partner or webinar.
{% enddocs %}

{% docs stg_marketing_spend__country_code %}
Upper-cased ISO country code of the market the spend targets.
{% enddocs %}

{% docs stg_marketing_spend__spend_dkk %}
Campaign spend for the week, in DKK.
{% enddocs %}

{% docs stg_marketing_spend__impressions %}
Ad impressions (newsletter: emails sent). Null for channels without
impressions, such as trade shows and outbound.
{% enddocs %}

{% docs stg_marketing_spend__clicks %}
Clicks on ads or newsletter links. Null where impressions are null.
{% enddocs %}

{# --------------------------------------------------------- stg_lead_assignments #}

{% docs stg_lead_assignments__lead_id %}
Lead the assignment is for (CRM lead id). One assignment per lead.
{% enddocs %}

{% docs stg_lead_assignments__lead_owner %}
Sales rep the lead was assigned to when it came in, trimmed. A lead that later
gets an opportunity keeps this rep on its first opportunity.
{% enddocs %}

{% docs stg_lead_assignments__assigned_on %}
Date the lead was assigned (the day it came in).
{% enddocs %}
