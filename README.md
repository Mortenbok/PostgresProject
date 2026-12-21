# postgres_project (dbt)

dbt project for the local PostgreSQL 19 server (`localhost:5432`).

| Target | Database      | User               |
|--------|---------------|--------------------|
| `dev`  | `development` | `development_user` |
| `test` | `test`        | `test_user`        |
| `prod` | `production`  | `production_user`  |

## Layout

```
raw           (sources, loaded outside dbt)
  -> staging      (views)   stg_customers, stg_orders, stg_order_items, stg_products,
                            stg_leads, stg_opportunities,
                            stg_support_tickets, stg_marketing_spend,
                            stg_lead_assignments
  -> intermediate (views)   int_leads_matched, int_account_owners
  -> marts        (tables)  fct_order_lines, fct_orders, fct_opportunities,
                            fct_support_tickets, dim_customers, dim_products,
                            dim_leads, rpt_funnel_by_source, rpt_marketing_roi,
                            rpt_sales_performance
security      (tables)  owner_scope (sales hierarchy, read by the row policies)
utilities     (tables)  metricflow_time_spine (calendar for the semantic layer)
```

Prefixes: `stg_` staging, `int_` intermediate, `dim_` dimension (who/what),
`fct_` fact (events you count or sum), `rpt_` report (aggregated for one use).
In a raw / staging / curated / analytics setup, `dim_`/`fct_` are curated and
`rpt_` is analytics.

### How CRM and shop data are stitched

```
lead --(lead_id)--> opportunity
  |
  +--(email, lower-cased + trimmed)--> customer --> orders --> revenue
```

- Leads and customers share no id; `int_leads_matched` joins them on
  normalised email and flags each person's earliest lead as `is_primary_lead`.
- `dim_customers` gains `acquisition_source` (primary lead's source, or
  `direct`), `days_lead_to_customer` and won-opportunity totals.
- `rpt_funnel_by_source` counts people (primary leads), not lead records:
  leads -> qualified -> with opportunity -> customers -> revenue.
- `tests/assert_won_opportunities_have_customer.sql` warns about won deals
  that can't be tied to a shop customer.

All raw data is generated sample data covering 2025-01-01 up to the day the
script runs: `setup/03_sample_data.sql` (deterministic for a given
`end_date`; run as `development_user`, ~1.5 minutes). It builds ~3,000
customers in 13 countries, ~33,000 orders, 63 products, ~6,500 leads and
~4,300 opportunities, with growth, seasonality, market and product launches,
price changes, discounts, returns and sloppy CRM input.

`setup/06_service_marketing_data.sql` (run after it, same `end_date`) adds two
more sources built on that data:

- `raw_support_tickets` (~3,600): service desk tickets for returns, delivery,
  payment, complaints and account questions, with regional agents, resolution
  times, satisfaction scores and a free-text subject (treated as personal
  data). Customers move from phone to chat in 2026.
- `raw_marketing_spend` (~5,000): weekly spend per channel and country with
  impressions and clicks. Channels match CRM lead sources, so
  `rpt_marketing_roi` sets spend against leads, customers and revenue.

`setup/07_lead_assignments.sql` (run after 03) adds `raw_lead_assignments`: the
CRM lead owner per lead, assigned to a rep of the lead's region when it comes
in. Leads that became an opportunity keep that opportunity's rep.

Re-run 03, 06 and 07 with a new `end_date` to roll the data forward, then
`dbt build`.

Schemas are named `staging` / `marts` in every environment
(see `macros/generate_schema_name.sql`). Revenue statuses are the
`revenue_statuses` var in `dbt_project.yml`.

## Setup

```powershell
uv venv .venv --python 3.12
uv pip install --python .venv -r requirements.txt
$env:DBT_PROFILES_DIR = "."        # use the repo's profiles.yml
.\.venv\Scripts\dbt.exe debug
```

Passwords are not stored in the repo. `profiles.yml` leaves the password empty,
so libpq reads `%APPDATA%\postgresql\pgpass.conf`. Set `DBT_PASSWORD` to override.

## Run

```powershell
.\.venv\Scripts\dbt.exe build                # dev (default)
.\.venv\Scripts\dbt.exe build --target test  # test
```

## CI/CD (GitHub Actions, self-hosted runner)

`.github/workflows/dbt.yml` runs on a self-hosted Windows runner on the PC that
hosts Postgres (label `postgres-local`), because GitHub's hosted runners can't
reach `localhost`.

| Git branch    | dbt target | Database      |
|---------------|------------|---------------|
| `development` | `dev`      | `development` |
| `test`        | `test`     | `test`        |
| `production`  | `prod`     | `production`  |

- Push to one of these branches -> `dbt build --target <target>`.
- Pull request into one of them -> `dbt compile` only (nothing is changed).
- Pull requests from forks never run on the runner. Keep the repo private:
  a self-hosted runner on a public repo can be abused via fork PRs.
- Run results (`run_results.json`, `manifest.json`, `dbt.log`) are uploaded as
  an artifact on every run.

Promotion flow: merge `development` -> `test` -> `production` via pull requests.

Runner setup (once): get a token from *Settings > Actions > Runners > New
self-hosted runner*, then

```powershell
powershell -ExecutionPolicy Bypass -File setup\register_runner.ps1 -Token <token>
```

This installs the runner in `%USERPROFILE%\actions-runner` and starts it as
your user at logon (scheduled task), so dbt can read your `pgpass.conf`. The
runner only works while you're logged in.

## Shared raw data

There is one real copy of the raw data: `development.raw`. In `test` and
`production`, `raw` is a schema of `postgres_fdw` foreign tables that read it
live through the read-only role `raw_reader`, so dbt's `source('raw', ...)`
works unchanged in every target. Writes to `raw` from test/prod are rejected.

Setup (as superuser; the password only needs to match across the three runs):

```powershell
psql -d development -v reader_password=$pw -f setup/01_raw_reader_role.sql
psql -d test       -v env_user=test_user       -v reader_password=$pw -f setup/02_link_raw.sql
psql -d production -v env_user=production_user -v reader_password=$pw -f setup/02_link_raw.sql
```

- New raw table in development: re-run `02_link_raw.sql` without the password
  to link it (`psql -d test -v env_user=test_user -f setup/02_link_raw.sql`).
- Column change on an existing raw table: drop that foreign table in test/prod
  (and dependent views; `dbt build` recreates them) and re-run `02_link_raw.sql`.
- test/prod builds need the development database to be up.

## Measures and the semantic layer

Business measures are defined once, in `models/marts/_semantic.yml`: 4 semantic
models (order lines, sales performance, funnel, marketing ROI) and 22 metrics
such as `revenue_dkk`, `win_rate`, `lead_to_customer_rate` and
`return_on_spend`. The rule:

- **Tables store additive parts** (counts, amounts). They can be summed over
  any slice: month, team, country, all.
- **Ratios are metrics**, computed from those parts at query time:
  `win_rate = sum(deals_won) / sum(deals_won + deals_lost)`. Never sum or
  average a stored ratio column; the dashboards re-aggregate from the parts.
- **Stored ratio columns are checked**: the `ratio_matches` test
  (`tests/generic/ratio_matches.sql`) fails if a report's ratio differs from
  its own parts. Ratio columns also carry `meta: {aggregation: ratio,
  numerator, denominator}` so tools and people can see how to re-aggregate.

The definitions are tool-neutral. dbt's semantic layer (MetricFlow) can serve
them, a Snowflake semantic view maps onto them one to one, and in a thin
Power BI model each metric is one DAX measure with the same formula. Access
rules still come from the database: a metric only ever sums the rows the
viewer's login may see. MetricFlow needs `metricflow_time_spine`
(`models/utilities`, engineers only).

## Access security on the marts

Security sits on the marts, the layer people query. `raw`, `staging` and
`intermediate` are granted only to `data_engineer`, so the rules can't be
bypassed by reading the layers below.

Thirteen groups (each has a demo login, `sales_manager` has three); 1-10 run
from narrowest to widest, 11-13 were added later:

| #  | Group                | Demo login       | Rows                         | PII     | Tables                              |
|----|----------------------|------------------|------------------------------|---------|-------------------------------------|
| 1  | `sales_rep`          | `demo_rep`       | own accounts                 | visible | shop + CRM marts (no funnel report) |
| 2  | `marketing_insights` | `demo_marketing` | all, totals only             | -       | `rpt_funnel_by_source`, `dim_products` |
| 3  | `sales_country`      | `demo_country`   | the login's country (DK)     | hidden  | all marts                           |
| 4  | `customer_service`   | `demo_service`   | the login's countries (Nordics) | visible | shop marts only (no CRM)         |
| 5  | `sales_nordics`      | `demo_nordics`   | DK, NO, SE, FI, IS           | hidden  | all marts                           |
| 6  | `sales_europe`       | `demo_europe`    | DE, NL, FR, BE, AT, ES, IT   | hidden  | all marts                           |
| 7  | `regional_manager`   | `demo_manager`   | the login's region (Europe)  | visible | all marts                           |
| 8  | `finance`            | `demo_finance`   | all countries                | hidden  | all marts                           |
| 9  | `analyst_all`        | `demo_analyst`   | all                          | visible | all marts                           |
| 10 | `data_engineer`      | `demo_engineer`  | all                          | visible | marts + raw, staging, intermediate  |
| 11 | `support_agent`      | `demo_support`   | the login's country (DK)     | visible | `dim_customers`, `fct_support_tickets` |
| 12 | `marketing_nordics`  | `demo_mkt_nordics` | DK, NO, SE, FI, IS, totals only | -   | `rpt_funnel_by_source`, `rpt_marketing_roi`, `dim_products` |
| 13 | `sales_manager`      | `demo_team_mgr`, `demo_director`, `demo_vp` | accounts of everyone below them in the sales org | visible | shop + CRM marts, `rpt_sales_performance` |

Support tickets also go to `sales_rep` (own accounts) and `customer_service`;
the marketing ROI report also goes to `marketing_insights`.

**Sales hierarchy.** `seeds/sales_org.csv` is the sales org (person, title,
manager): VP Maria Olsen > two sales directors > four team managers > ten
reps. `models/security/owner_scope.sql` walks it with a recursive CTE, so a
login in `owner_access.csv` gets its own name *plus everyone below it*:

| Login           | Is             | Sees reps                       |
|-----------------|----------------|---------------------------------|
| `demo_rep`      | Anne Holm      | herself                         |
| `demo_team_mgr` | Karin Dahl     | her 3 reps (Nordics North)      |
| `demo_director` | Henrik Sand    | his 2 team managers' 5 reps     |
| `demo_vp`       | Maria Olsen    | all 10 reps                     |

Changing who reports to whom is a one-line edit in `sales_org.csv` and a
`dbt build`; no grants change. `rpt_sales_performance` (month x rep x country:
leads assigned, opportunities and pipeline created, deals won/lost, won
amount, win rate, team manager, director) is listed in var `restricted_models`,
so only groups that name it get it: `sales_rep`, `sales_manager` and, via
`extra_models`, `data_engineer`. Groups without a `models` list (all marts)
do not get it.

PII columns: `full_name` and `email` on `dim_customers` / `dim_leads`, and
`opportunity_name` on `fct_opportunities` (it starts with the person's
surname), and `subject` on `fct_support_tickets` (free text that can hold a
name). `dim_products` has no row filter. US rows are visible only to
groups with all countries.

How it is built:

- **Roles**: `setup/04_security_roles.sql` (superuser, safe to re-run)
  creates the groups and demo logins; roles are cluster-wide, so they work in
  all three databases. `setup/05_demo_passwords.ps1` gives the demo logins new
  random passwords and stores them only in your `pgpass.conf`.
- **Tables and columns per group**: var `mart_access` in `dbt_project.yml`
  (`pii` and an optional `models` list). PII is enforced with column grants,
  so `select *` or `select email` fails for groups without it.
- **Rows** (Postgres row-level security), from seeds in schema `security`:
  - `seeds/region_access.csv`: countries per role (`*` = all). The role can be
    a group (everyone in `sales_nordics`) or a single login (a
    `sales_country` or `regional_manager` member gets their own countries).
  - `seeds/owner_access.csv`: which CRM sales owner a login is, expanded down
    the sales org into `security.owner_scope`. Rows whose `account_owner` (on
    `fct_opportunities` / `rpt_sales_performance`: `sales_owner`) is in the
    login's scope are visible to it.
  A row is visible if either rule matches; no match means no rows.
- **Account owner**: `int_account_owners` takes the rep the lead was assigned
  to in the CRM (`stg_lead_assignments`), so a rep also sees their own leads
  that have not become an opportunity yet; customers, their orders, tickets and
  leads carry it as `account_owner`. Customers who did not come in via a lead
  have no owner.
- `macros/secure_mart.sql` runs as a post-hook on each mart (configured in
  `models/marts/_marts.yml`) and re-creates the grants and the `row_access`
  policy every build, because dbt recreates the tables. Schema grants and the
  engineer's lower-layer grants run once in `on-run-end`.

The dbt user owns the tables and bypasses row-level security (downstream
models need all rows), so never test the rules logged in as it.
`data_engineer` can read `raw` in development only: in test and production
`raw` is foreign tables, which need a user mapping per role.

Give a person access: create their login, `grant <group> to <login>`, and if
the group's scope is per person, add them to `region_access.csv` (countries)
or `owner_access.csv` (rep or manager name; a new rep goes in `sales_org.csv`). Add a group: add it to
`04_security_roles.sql`, to `mart_access`, and to the seeds if it needs rows.
Then `dbt build`.

### Test dashboards

`dashboards/app.py` is a Streamlit app that logs in as a demo login you pick
and shows sales, customers, pipeline, funnel, support and marketing ROI
dashboards. Every visual responds to the sidebar filters (period, country,
lead source, sales rep, product category, lost reason):

- **Click to filter**: click a bar, segment or bubble and its value becomes the
  filter for every chart (*Clear filters* resets). Charts that combine layers
  (labels on bars, the break-even line) can't be clicked; Streamlit doesn't
  support selections on them.
- **Drill down**: each tab has a *Drill down* expander with the rows behind
  its charts (first 500), respecting the filters and the login's access; PII
  columns are left out for groups without PII. On *Pipeline*, pick a band of
  the lead flow to list those leads.
- **Sales team**: a heatmap of rep x month for the chosen metric (won amount,
  deals won, win rate, opportunities, leads), won amount per rep coloured by
  team, and a per-team table. Click a cell to list that rep's deals that
  month. What a manager sees is decided by the database (above), not the app.

Two tabs compare all logins side by side, each cell queried as that login:

- *Compare groups*: a map placing every group by row reach and detail (worked
  out live from what its login can query), a heatmap of the share of each
  table every group sees, and one customer record as every group sees it.
- *Access check*: raw counts and refusals per login and table.

```powershell
uv pip install --python .venv -r dashboards/requirements.txt
.\.venv\Scripts\streamlit.exe run dashboards\app.py
```

The demo logins' passwords are in `pgpass.conf`; run
`setup\05_demo_passwords.ps1` to (re)generate them.
