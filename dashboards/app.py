"""Test dashboards for the security on the marts.

Pick a demo login in the sidebar; every query runs as that Postgres role, so
what you see is exactly what row-level security, column grants and table
grants allow. Passwords come from pgpass.conf (setup/05_demo_passwords.ps1).

    .\\.venv\\Scripts\\streamlit.exe run dashboards\\app.py
"""

import altair as alt
import pandas as pd
import psycopg
import streamlit as st
from psycopg.types.numeric import FloatLoader

# Demo login -> (group, what the group may see). Narrowest first.
LOGINS = {
    "demo_rep":       ("sales_rep",          "Own accounts only (Anne Holm); names and emails visible"),
    "demo_marketing": ("marketing_insights", "Funnel report and products only; no customer-level data"),
    "demo_country":   ("sales_country",      "Assigned country (DK); no names or emails"),
    "demo_service":   ("customer_service",   "Assigned countries (Nordics); shop data with names and emails; no CRM"),
    "demo_nordics":   ("sales_nordics",      "DK, NO, SE, FI, IS; no names or emails"),
    "demo_europe":    ("sales_europe",       "DE, NL, FR, BE, AT, ES, IT; no names or emails"),
    "demo_manager":   ("regional_manager",   "Assigned region (Europe); names and emails visible"),
    "demo_finance":   ("finance",            "All countries; no names or emails"),
    "demo_analyst":   ("analyst_all",        "All countries, all columns, all marts"),
    "demo_engineer":  ("data_engineer",      "Everything, including raw, staging and intermediate"),
}
DATABASES = ["development", "test", "production"]

st.set_page_config(page_title="Mart security test", page_icon=":lock:", layout="wide")


# ------------------------------------------------------------------ data access
class NoAccess(Exception):
    """Postgres refused the query (table, column or schema privilege)."""


@st.cache_resource(show_spinner=False)
def connect(user: str, db: str) -> psycopg.Connection:
    # No password argument: libpq reads it from pgpass.conf.
    conn = psycopg.connect(host="localhost", port=5432, dbname=db, user=user, autocommit=True)
    # Load Postgres numeric as float instead of Decimal, so pandas/charts treat it as a number.
    conn.adapters.register_loader("numeric", FloatLoader)
    return conn


@st.cache_data(ttl=60, show_spinner=False)
def run(user: str, db: str, sql: str) -> pd.DataFrame:
    with connect(user, db).cursor() as cur:
        cur.execute(sql)
        return pd.DataFrame(cur.fetchall(), columns=[d.name for d in cur.description])


def query(user: str, db: str, sql: str) -> tuple[pd.DataFrame | None, str | None]:
    """Run as `user`; return (rows, None) or (None, Postgres error message)."""
    try:
        return run(user, db, sql), None
    except psycopg.errors.InsufficientPrivilege as e:
        return None, str(e).splitlines()[0]


def must(sql: str) -> pd.DataFrame:
    df, err = query(user, db, sql)
    if err:
        raise NoAccess(err)
    return df


def section(tab, render) -> None:
    """Render a tab; if the group may not read what it needs, say so instead."""
    with tab:
        try:
            render()
        except NoAccess as e:
            st.warning(f"Your group has no access to this data. Postgres says: *{e}*")


def dkk(x) -> str:
    return f"{x or 0:,.0f}"


# --------------------------------------------------------------------- sidebar
with st.sidebar:
    st.header("Log in as")
    user = st.radio("Demo login", list(LOGINS), label_visibility="collapsed",
                    format_func=lambda u: f"{u}  ({LOGINS[u][0]})")
    st.caption(LOGINS[user][1])
    db = st.selectbox("Database", DATABASES)
    if st.button("Refresh data"):
        st.cache_data.clear()

try:
    connect(user, db)
except psycopg.OperationalError as e:
    st.error(f"Could not log in as {user} to {db}: {str(e).strip().splitlines()[-1]}")
    st.stop()

groups_sql = ", ".join(f"'{g}'" for g, _ in LOGINS.values())
me = must(f"""
    select current_user as login,
           (select string_agg(r.rolname, ', ') from pg_roles r
             where r.rolname in ({groups_sql})
               and pg_has_role(current_user, r.oid, 'MEMBER')) as groups
""").iloc[0]
countries, err = query(user, db, """
    select string_agg(distinct country_code, ', ' order by country_code) as c from marts.dim_customers""")
visible = "no customer-level access" if err else (countries.iat[0, 0] or "none")

st.title("Shop & CRM dashboards")
st.markdown(
    f"Logged in to **{db}** as **{me.login}** (group **{me.groups or 'none'}**). "
    f"Customer countries visible: **{visible}**"
)

sales, customers, pipeline, funnel, access = st.tabs(
    ["Sales", "Customers", "Pipeline", "Funnel", "Access check"]
)


# ----------------------------------------------------------------------- sales
def render_sales():
    k = must("""
        select coalesce(sum(line_amount_dkk) filter (where is_revenue), 0)::float8 as revenue,
               count(distinct order_id)    as orders,
               count(distinct customer_id) as customers
        from marts.fct_order_lines
    """).iloc[0]
    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Revenue (DKK)", dkk(k.revenue))
    c2.metric("Orders", f"{int(k.orders):,}")
    c3.metric("Ordering customers", f"{int(k.customers):,}")
    c4.metric("Revenue per order (DKK)", dkk(k.revenue / k.orders) if k.orders else "-")

    by_month = must("""
        select date_trunc('month', ordered_on)::date as month, country_code,
               sum(line_amount_dkk)::float8 as revenue_dkk
        from marts.fct_order_lines
        where is_revenue
        group by 1, 2
    """)
    st.subheader("Revenue by month and country")
    st.altair_chart(
        alt.Chart(by_month).mark_bar().encode(
            x=alt.X("yearmonth(month):T", title=None),
            y=alt.Y("sum(revenue_dkk):Q", title="Revenue (DKK)"),
            color=alt.Color("country_code:N", title="Country"),
            tooltip=["yearmonth(month):T", "country_code", alt.Tooltip("sum(revenue_dkk):Q", format=",.0f")],
        ),
    )

    left, right = st.columns(2)
    with left:
        st.subheader("Revenue by country")
        st.bar_chart(by_month.groupby("country_code")["revenue_dkk"].sum(), horizontal=True)
    with right:
        st.subheader("Revenue by product category")
        cat = must("""
            select p.category, sum(l.line_amount_dkk)::float8 as revenue_dkk
            from marts.fct_order_lines l
            join marts.dim_products p using (product_id)
            where l.is_revenue
            group by 1
        """)
        st.bar_chart(cat.set_index("category")["revenue_dkk"], horizontal=True)


# ------------------------------------------------------------------- customers
def render_customers():
    k = must("""
        select count(*) as customers,
               count(*) filter (where acquisition_source <> 'direct') as from_leads,
               coalesce(sum(lifetime_revenue_dkk), 0)::float8 as revenue
        from marts.dim_customers
    """).iloc[0]
    c1, c2, c3 = st.columns(3)
    c1.metric("Customers", f"{int(k.customers):,}")
    c2.metric("Came in via a lead", f"{int(k.from_leads):,}")
    c3.metric("Lifetime revenue (DKK)", dkk(k.revenue))

    st.subheader("Customers by acquisition source")
    src = must("select acquisition_source, count(*) as customers from marts.dim_customers group by 1")
    st.bar_chart(src.set_index("acquisition_source")["customers"], horizontal=True)

    st.subheader("Top customers by lifetime revenue")
    cols = """country_code, acquisition_source, account_owner, order_count,
              lifetime_revenue_dkk::float8 as lifetime_revenue_dkk, first_order_on"""
    top, err = query(user, db, f"""
        select customer_id, full_name, email, {cols}
        from marts.dim_customers order by lifetime_revenue_dkk desc limit 20""")
    if err:
        st.info("Names and emails are hidden for your group (column privileges).")
        top = must(f"select customer_id, {cols} from marts.dim_customers order by lifetime_revenue_dkk desc limit 20")
    st.dataframe(top, hide_index=True, width="stretch")


# -------------------------------------------------------------------- pipeline
def render_pipeline():
    k = must("""
        select count(*) as opps,
               count(*) filter (where not is_closed) as open_opps,
               coalesce(sum(amount_dkk) filter (where is_won), 0)::float8 as won,
               coalesce(sum(amount_dkk) filter (where not is_closed), 0)::float8 as open_amount
        from marts.fct_opportunities
    """).iloc[0]
    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Opportunities", f"{int(k.opps):,}")
    c2.metric("Open", f"{int(k.open_opps):,}")
    c3.metric("Won (DKK)", dkk(k.won))
    c4.metric("Open pipeline (DKK)", dkk(k.open_amount))

    stages = ["prospecting", "proposal", "negotiation", "closed_won", "closed_lost"]
    opp = must("""
        select stage, sales_owner, count(*) as opportunities, sum(amount_dkk)::float8 as amount_dkk
        from marts.fct_opportunities group by 1, 2
    """)
    st.subheader("Opportunities by stage and sales owner")
    st.altair_chart(
        alt.Chart(opp).mark_bar().encode(
            x=alt.X("stage:N", sort=stages, title=None),
            y=alt.Y("sum(opportunities):Q", title="Opportunities"),
            color=alt.Color("sales_owner:N", title="Owner"),
            tooltip=["stage", "sales_owner", "opportunities", alt.Tooltip("amount_dkk:Q", format=",.0f")],
        ),
    )

    st.subheader("Open opportunities")
    cols = "opportunity_id, country_code, lead_source, sales_owner, stage, amount_dkk::float8 as amount_dkk, close_on"
    rows, err = query(user, db, f"""
        select opportunity_name, {cols} from marts.fct_opportunities
        where not is_closed order by amount_dkk desc""")
    if err:
        st.info("Opportunity names are hidden for your group (they contain people's surnames).")
        rows = must(f"select {cols} from marts.fct_opportunities where not is_closed order by amount_dkk desc")
    st.dataframe(rows, hide_index=True, width="stretch")


# ---------------------------------------------------------------------- funnel
def render_funnel():
    f = must("""
        select lead_source,
               sum(leads) as leads,
               sum(qualified_leads) as qualified,
               sum(leads_with_opportunity) as with_opportunity,
               sum(customers) as customers,
               sum(customer_revenue_dkk)::float8 as customer_revenue_dkk
        from marts.rpt_funnel_by_source
        group by 1
        order by leads desc
    """)
    if f.empty:
        st.info("The funnel report has no rows for your group (row-level security).")
        return
    total = f[["leads", "qualified", "with_opportunity", "customers"]].sum()
    st.subheader("Lead funnel (people, not lead records)")
    steps = pd.DataFrame({"step": total.index, "people": total.values})
    st.altair_chart(
        alt.Chart(steps).mark_bar().encode(
            y=alt.Y("step:N", sort=list(total.index), title=None),
            x=alt.X("people:Q", title="People"),
            tooltip=["step", "people"],
        ),
    )
    st.subheader("By lead source")
    f["lead_to_customer"] = (f["customers"] / f["leads"]).round(3)
    st.dataframe(f, hide_index=True, width="stretch")


# ---------------------------------------------------------------- access check
CHECKS = {
    "customers": "select count(*) from marts.dim_customers",
    "leads": "select count(*) from marts.dim_leads",
    "orders": "select count(*) from marts.fct_orders",
    "order lines": "select count(*) from marts.fct_order_lines",
    "opportunities": "select count(*) from marts.fct_opportunities",
    "funnel leads": "select sum(leads)::int from marts.rpt_funnel_by_source",
    "products": "select count(*) from marts.dim_products",
    "countries": "select count(distinct country_code) from marts.dim_customers",
    "sales owners": "select count(distinct sales_owner) from marts.fct_opportunities",
    "email (PII)": "select count(email) from marts.dim_customers",
    "opp. name (PII)": "select count(opportunity_name) from marts.fct_opportunities",
    "staging": "select count(*) from staging.stg_customers",
    "intermediate": "select count(*) from intermediate.int_leads_matched",
    "raw": "select count(*) from raw.raw_customers",
}


def render_access():
    st.markdown(
        "Every cell runs as that row's login. A number is what Postgres let through "
        "(row-level security decides how many rows); ⛔ means Postgres refused the query "
        "(no table, column or schema privilege)."
    )
    grid = []
    for login, (group, _) in LOGINS.items():
        row = {"login": login, "group": group}
        for name, sql in CHECKS.items():
            try:
                df, err = query(login, db, sql)
            except psycopg.Error:  # e.g. schema missing in this database
                df, err = None, "error"
            row[name] = "⛔" if err else f"{int(df.iat[0, 0] or 0):,}"
        grid.append(row)
    st.dataframe(pd.DataFrame(grid), hide_index=True, width="stretch")

    st.subheader("The groups")
    st.dataframe(
        pd.DataFrame([{"#": i, "group": g, "demo login": login, "may see": desc}
                      for i, (login, (g, desc)) in enumerate(LOGINS.items(), start=1)]),
        hide_index=True, width="stretch",
    )


section(sales, render_sales)
section(customers, render_customers)
section(pipeline, render_pipeline)
section(funnel, render_funnel)
section(access, render_access)
