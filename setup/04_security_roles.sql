-- Run once as a superuser (any database). Roles are cluster-wide, so the same
-- groups work in development, test and production. Safe to re-run.
--
--   psql -d postgres -f setup/04_security_roles.sql
--   powershell -ExecutionPolicy Bypass -File setup\05_demo_passwords.ps1
--
-- Creates the 13 access groups (NOLOGIN) and demo logins (one per group;
-- three for sales_manager, one per management level). The
-- demo logins get random passwords from 05_demo_passwords.ps1 (stored only in
-- your pgpass.conf). What each group may see is configured in dbt:
-- var('mart_access') in dbt_project.yml plus seeds/region_access.csv and
-- seeds/owner_access.csv; macros/secure_mart.sql applies it on every build.
--
--  #  group               demo login       rows                     PII  tables
--  1  sales_rep           demo_rep         own accounts             yes  shop + CRM marts
--  2  marketing_insights  demo_marketing   all (totals only)        -    funnel report, products
--  3  sales_country       demo_country     the login's country      no   all marts
--  4  customer_service    demo_service     the login's countries    yes  shop marts (no CRM)
--  5  sales_nordics       demo_nordics     DK, NO, SE, FI, IS       no   all marts
--  6  sales_europe        demo_europe      DE, NL, FR, BE, AT, ES, IT no all marts
--  7  regional_manager    demo_manager     the login's region       yes  all marts
--  8  finance             demo_finance     all countries            no   all marts
--  9  analyst_all         demo_analyst     all                      yes  all marts
-- 10  data_engineer       demo_engineer    all                      yes  marts + raw/staging/intermediate
-- 11  support_agent       demo_support     the login's country      yes  customers + support tickets
-- 12  marketing_nordics   demo_mkt_nordics DK, NO, SE, FI, IS (totals) -  funnel + marketing ROI reports
-- 13  sales_manager       demo_team_mgr    team manager: their team yes  sales marts + sales performance
--                         demo_director    director: their teams
--                         demo_vp          VP Sales: every rep
\set ON_ERROR_STOP on

create temp table access_groups (n int, group_role text, demo_login text);
insert into access_groups values
    ( 1, 'sales_rep',          'demo_rep'),
    ( 2, 'marketing_insights', 'demo_marketing'),
    ( 3, 'sales_country',      'demo_country'),
    ( 4, 'customer_service',   'demo_service'),
    ( 5, 'sales_nordics',      'demo_nordics'),
    ( 6, 'sales_europe',       'demo_europe'),
    ( 7, 'regional_manager',   'demo_manager'),
    ( 8, 'finance',            'demo_finance'),
    ( 9, 'analyst_all',        'demo_analyst'),
    (10, 'data_engineer',      'demo_engineer'),
    (11, 'support_agent',      'demo_support'),
    (12, 'marketing_nordics',  'demo_mkt_nordics'),
    (13, 'sales_manager',      'demo_team_mgr'),
    (13, 'sales_manager',      'demo_director'),
    (13, 'sales_manager',      'demo_vp');

-- Create what's missing; make the demo logins members of their group.
select distinct format('create role %I nologin', group_role)
from access_groups
where not exists (select from pg_roles where rolname = group_role) \gexec

select format('create role %I login', demo_login)
from access_groups
where not exists (select from pg_roles where rolname = demo_login) \gexec

select format('grant %I to %I', group_role, demo_login)
from access_groups \gexec

select distinct format('grant connect on database development, test, production to %I', group_role)
from access_groups \gexec

select n, group_role, demo_login from access_groups order by n;
