"""Test dashboards for the security on the marts.

Pick a demo login in the sidebar; every query runs as that Postgres role, so
what you see is exactly what row-level security, column grants and table
grants allow. Passwords come from pgpass.conf (setup/05_demo_passwords.ps1).

Filters in the sidebar apply to every chart. Clicking a bar, segment or
bubble sets the matching filter; each tab ends with a drill-down to the rows
behind its charts (still subject to the same security).

    .\\.venv\\Scripts\\streamlit.exe run dashboards\\app.py
"""

import datetime as dt

import altair as alt
import pandas as pd
import plotly.graph_objects as go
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
    "demo_analyst":   ("analyst_all",        "All countries, all columns, all marts (not sales performance)"),
    "demo_engineer":  ("data_engineer",      "Everything, including raw, staging and intermediate"),
    "demo_support":     ("support_agent",     "Assigned country (DK); customers and their support tickets, with names; no orders or pipeline"),
    "demo_mkt_nordics": ("marketing_nordics", "Nordic totals only: funnel and marketing ROI reports, products"),
    "demo_team_mgr":  ("sales_manager",      "Team manager Karin Dahl: her team's accounts and performance (3 reps)"),
    "demo_director":  ("sales_manager",      "Sales director Henrik Sand: both Nordic teams (5 reps)"),
    "demo_vp":        ("sales_manager",      "VP Sales Maria Olsen: every sales rep"),
}
DATABASES = ["development", "test", "production"]

# The two scales the groups differ on (Compare groups tab). Placement is
# worked out live from what each login can actually query.
REACH = ["Own / team accounts", "One country", "Nordics", "Europe", "All countries"]
DETAIL = ["Totals only", "Detail rows", "Personal data", "Source layers"]
NORDICS = {"DK", "NO", "SE", "FI", "IS"}
EUROPE = {"DE", "NL", "FR", "BE", "AT", "ES", "IT"}

# Filter choices. Fixed lists (not queried), so a filter never reveals values
# the login could not see anyway.
COUNTRIES = ["AT", "BE", "DE", "DK", "ES", "FI", "FR", "IS", "IT", "NL", "NO", "SE", "US"]
SOURCES = ["web", "paid_social", "referral", "newsletter", "trade_show", "outbound", "partner", "webinar", "direct"]
REPS = ["Anne Holm", "Jonas Berg", "Mikko Laine", "Sofie Lund", "Mads Krogh",
        "Lena Fischer", "Pieter de Vries", "Camille Moreau", "Marco Bianchi", "Emily Carter"]
CATEGORIES = ["Home", "Kitchen", "Office", "Outdoor", "Sport", "Toys"]
REASONS = ["return", "delivery", "product_question", "cancellation", "payment", "complaint", "account", "other"]
MONTHS = [str(p) for p in pd.period_range("2023-01", dt.date.today().strftime("%Y-%m"), freq="M")]

FILTERS = {  # session key -> (label, choices, default)
    "f_countries": ("Country", COUNTRIES, []),
    "f_sources": ("Lead source / channel", SOURCES, []),
    "f_reps": ("Sales rep", REPS, []),
    "f_categories": ("Product category", CATEGORIES, []),
    "f_reasons": ("Ticket reason", REASONS, []),
}
DEFAULT_PERIOD = ("2025-01", MONTHS[-1])

st.set_page_config(page_title="Mart security test", page_icon=":lock:", layout="wide")


# ------------------------------------------------------------------ data access
class NoAccess(Exception):
    """Postgres refused the query (table, column or schema privilege)."""


class NotDeployed(Exception):
    """The table does not exist in this database (not built there yet)."""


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
    except psycopg.errors.UndefinedTable as e:
        raise NotDeployed(str(e).splitlines()[0]) from e


def probe(login: str, sql: str) -> tuple[str, object]:
    """Run `sql` as `login`: ("ok", first value) / ("denied", None) / ("missing", None)."""
    try:
        df, err = query(login, db, sql)
    except NotDeployed:
        return "missing", None
    except psycopg.Error:
        return "error", None
    if err:
        return "denied", None
    return "ok", (df.iat[0, 0] if len(df) else None)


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
        except NotDeployed as e:
            st.info(f"This data is not built in **{db}** yet (*{e}*). Deploy the latest dbt project there.")


def dkk(x) -> str:
    return f"{x or 0:,.0f}"


# --------------------------------------------------------------------- filters
def lit(values) -> str:
    return ", ".join("'" + str(v).replace("'", "''") + "'" for v in values)


def period() -> tuple[str, str]:
    """The sidebar period as (start, end) month strings, robust to a single value."""
    v = st.session_state.get("f_period") or DEFAULT_PERIOD
    if isinstance(v, str):
        v = (v, v)
    v = tuple(v)
    return (v[0], v[-1]) if v else DEFAULT_PERIOD


def where(date=None, country=None, source=None, rep=None, category=None, reason=None,
          extra=()) -> str:
    """SQL WHERE for the sidebar filters. Each argument names the column (or
    expression) a filter applies to in this query; None = filter not relevant."""
    s = st.session_state
    conds = list(extra)
    if date:
        start, end = period()
        end_excl = (pd.Period(end, freq="M") + 1).strftime("%Y-%m-01")
        conds.append(f"{date} >= date '{start}-01' and {date} < date '{end_excl}'")
    for column, key in [(country, "f_countries"), (source, "f_sources"), (rep, "f_reps"),
                        (category, "f_categories"), (reason, "f_reasons")]:
        if column and s[key]:
            conds.append(f"{column} in ({lit(s[key])})")
    return ("where " + " and ".join(conds)) if conds else ""


def clear_filters() -> None:
    st.session_state.pop("f_period", None)  # the slider falls back to value=DEFAULT_PERIOD
    for key, (_, _, default) in FILTERS.items():
        st.session_state[key] = list(default)


def on_click(chart_key: str, field: str, filter_key: str):
    """Callback for a clickable chart: the clicked value becomes the filter."""
    def apply():
        event = st.session_state.get(chart_key) or {}
        values = []
        for points in (event.get("selection") or {}).values():
            for p in points or []:
                v = p.get(field) if isinstance(p, dict) else None
                if v is not None:
                    values.append(str(v))
        allowed = FILTERS[filter_key][1]
        values = [v for v in allowed if v in set(values)]  # keep the list's order; drop unknowns
        if values:
            st.session_state[filter_key] = values
    return apply


def clickable(chart, key: str, field: str, filter_key: str) -> None:
    """Show a (single-view) Altair chart where clicking a mark filters on `field`.
    Streamlit does not support selections on layered charts."""
    pick = alt.selection_point(name="pick", fields=[field], on="click")
    chart = chart.add_params(pick).encode(opacity=alt.condition(pick, alt.value(1.0), alt.value(0.45)))
    st.altair_chart(chart, key=key, on_select=on_click(key, field, filter_key), selection_mode="pick")


def drill(title: str, full_sql: str, safe_sql: str | None = None, hidden_note: str = "") -> None:
    """Expandable table of the rows behind the charts (max 500)."""
    with st.expander(f"🔎 Drill down: {title}"):
        df, err = query(user, db, full_sql)
        if err and safe_sql:
            st.caption(hidden_note or "Personal data columns are hidden for your group.")
            df = must(safe_sql)
        elif err:
            raise NoAccess(err)
        st.dataframe(df, hide_index=True, width="stretch")
        st.caption(f"{len(df):,} rows" + (" (first 500)" if len(df) == 500 else "")
                   + " · respects the filters and your group's access")


# --------------------------------------------------------------------- sidebar
for _key, (_, _, _default) in FILTERS.items():
    st.session_state.setdefault(_key, list(_default))

with st.sidebar:
    st.header("Log in as")
    user = st.radio("Demo login", list(LOGINS), label_visibility="collapsed",
                    format_func=lambda u: f"{u}  ({LOGINS[u][0]})")
    st.caption(LOGINS[user][1])
    db = st.selectbox("Database", DATABASES)
    if st.button("Refresh data"):
        st.cache_data.clear()

    st.header("Filters")
    st.caption("Apply to every chart. Click a bar, segment or bubble to set one.")
    st.select_slider("Period", options=MONTHS, value=DEFAULT_PERIOD, key="f_period")
    for _key, (_label, _choices, _) in FILTERS.items():
        st.multiselect(_label, _choices, key=_key, placeholder="All")
    st.button("Clear filters", on_click=clear_filters)

try:
    connect(user, db)
except psycopg.OperationalError as e:
    st.error(f"Could not log in as {user} to {db}: {str(e).strip().splitlines()[-1]}")
    st.stop()

groups_sql = ", ".join(f"'{g}'" for g in sorted({g for g, _ in LOGINS.values()}))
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
active = [f"**{period()[0]} – {period()[1]}**"]
active += [f"{label}: **{', '.join(st.session_state[k])}**"
           for k, (label, _, _) in FILTERS.items() if st.session_state[k]]
st.caption("Filters: " + " · ".join(active))

(sales, customers, pipeline, team, funnel, support, marketing, compare, access) = st.tabs(
    ["Sales", "Customers", "Pipeline", "Sales team", "Funnel", "Support", "Marketing ROI",
     "Compare groups", "Access check"]
)


# ----------------------------------------------------------------------- sales
def render_sales():
    # order lines filtered by the sidebar; lead source via the customer's acquisition source
    w = where(date="l.ordered_on", country="l.country_code", rep="l.account_owner", category="p.category",
              extra=["l.is_revenue"] + ([f"l.customer_id in (select customer_id from marts.dim_customers "
                                         f"where acquisition_source in ({lit(st.session_state.f_sources)}))"]
                                        if st.session_state.f_sources else []))
    base = f"from marts.fct_order_lines l join marts.dim_products p using (product_id) {w}"
    k = must(f"""
        select coalesce(sum(l.line_amount_dkk), 0)::float8 as revenue,
               count(distinct l.order_id) as orders, count(distinct l.customer_id) as customers {base}
    """).iloc[0]
    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Revenue (DKK)", dkk(k.revenue))
    c2.metric("Orders", f"{int(k.orders):,}")
    c3.metric("Ordering customers", f"{int(k.customers):,}")
    c4.metric("Revenue per order (DKK)", dkk(k.revenue / k.orders) if k.orders else "-")

    by_month = must(f"""
        select date_trunc('month', l.ordered_on)::date as month, l.country_code,
               sum(l.line_amount_dkk)::float8 as revenue_dkk {base} group by 1, 2""")
    st.subheader("Revenue by month and country")
    clickable(alt.Chart(by_month).mark_bar().encode(
        x=alt.X("yearmonth(month):T", title=None),
        y=alt.Y("sum(revenue_dkk):Q", title="Revenue (DKK)"),
        color=alt.Color("country_code:N", title="Country"),
        tooltip=["yearmonth(month):T", "country_code", alt.Tooltip("sum(revenue_dkk):Q", format=",.0f")],
    ), "sales_month", "country_code", "f_countries")

    left, right = st.columns(2)
    with left:
        st.subheader("Revenue by country")
        by_c = by_month.groupby("country_code", as_index=False)["revenue_dkk"].sum()
        clickable(alt.Chart(by_c).mark_bar(cornerRadiusEnd=3).encode(
            y=alt.Y("country_code:N", sort="-x", title=None),
            x=alt.X("revenue_dkk:Q", title="Revenue (DKK)"),
            tooltip=["country_code", alt.Tooltip("revenue_dkk:Q", format=",.0f")],
        ), "sales_country", "country_code", "f_countries")
    with right:
        st.subheader("Revenue by product category")
        cat = must(f"select p.category, sum(l.line_amount_dkk)::float8 as revenue_dkk {base} group by 1")
        clickable(alt.Chart(cat).mark_bar(cornerRadiusEnd=3).encode(
            y=alt.Y("category:N", sort="-x", title=None),
            x=alt.X("revenue_dkk:Q", title="Revenue (DKK)"),
            tooltip=["category", alt.Tooltip("revenue_dkk:Q", format=",.0f")],
        ), "sales_category", "category", "f_categories")

    drill("order lines", f"""
        select l.order_item_id, l.order_id, l.ordered_on, l.country_code, l.account_owner,
               p.product_name, p.category, l.quantity, l.unit_price_dkk, l.line_amount_dkk::float8 as line_amount_dkk,
               l.status
        {base} order by l.ordered_on desc, l.order_item_id limit 500""")


# ------------------------------------------------------------------- customers
def render_customers():
    w = where(date="signed_up_on", country="country_code", source="acquisition_source", rep="account_owner")
    k = must(f"""
        select count(*) as customers,
               count(*) filter (where acquisition_source <> 'direct') as from_leads,
               coalesce(sum(lifetime_revenue_dkk), 0)::float8 as revenue
        from marts.dim_customers {w}
    """).iloc[0]
    c1, c2, c3 = st.columns(3)
    c1.metric("Customers signed up in the period", f"{int(k.customers):,}")
    c2.metric("Came in via a lead", f"{int(k.from_leads):,}")
    c3.metric("Their lifetime revenue (DKK)", dkk(k.revenue))

    left, right = st.columns(2)
    with left:
        st.subheader("By acquisition source")
        src = must(f"select acquisition_source, count(*) as customers from marts.dim_customers {w} group by 1")
        clickable(alt.Chart(src).mark_bar(cornerRadiusEnd=3).encode(
            y=alt.Y("acquisition_source:N", sort="-x", title=None),
            x=alt.X("customers:Q", title="Customers"),
            tooltip=["acquisition_source", "customers"],
        ), "cust_source", "acquisition_source", "f_sources")
    with right:
        st.subheader("By country")
        ctry = must(f"select country_code, count(*) as customers from marts.dim_customers {w} group by 1")
        clickable(alt.Chart(ctry).mark_bar(cornerRadiusEnd=3).encode(
            y=alt.Y("country_code:N", sort="-x", title=None),
            x=alt.X("customers:Q", title="Customers"),
            tooltip=["country_code", "customers"],
        ), "cust_country", "country_code", "f_countries")

    cols = """customer_id, country_code, acquisition_source, account_owner, signed_up_on, order_count,
              lifetime_revenue_dkk::float8 as lifetime_revenue_dkk, first_order_on, last_order_on"""
    drill("customers (by lifetime revenue)",
          f"select full_name, email, {cols} from marts.dim_customers {w} order by lifetime_revenue_dkk desc limit 500",
          f"select {cols} from marts.dim_customers {w} order by lifetime_revenue_dkk desc limit 500",
          "Names and emails are hidden for your group (column privileges).")


# -------------------------------------------------------------------- pipeline
# Same colour per outcome in every pipeline visual.
OUTCOMES = {
    "Closed won": "#43a047",
    "Closed lost": "#e53935",
    "Still open": "#f9a825",
    "No opportunity": "#b0bec5",
}
OUTCOME_SQL = """case when o.lead_id is null then 'No opportunity'
                      when o.won        then 'Closed won'
                      when o.still_open then 'Still open'
                      else 'Closed lost' end"""
OPP_BY_LEAD = """(select lead_id, bool_or(is_won) as won, bool_or(not is_closed) as still_open,
                         sum(amount_dkk) filter (where is_won) as won_dkk
                  from marts.fct_opportunities group by lead_id)"""


def rgba(hex_color: str, alpha: float) -> str:
    h = hex_color.lstrip("#")
    return f"rgba({int(h[0:2], 16)}, {int(h[2:4], 16)}, {int(h[4:6], 16)}, {alpha})"


def render_lead_flow():
    """Leads -> opportunity or not -> closed won / closed lost / still open."""
    w = where(date="l.created_on", country="l.country_code", source="l.lead_source", rep="l.account_owner")
    df = must(f"""
        select l.lead_source, {OUTCOME_SQL} as outcome, count(*) as leads,
               coalesce(sum(o.won_dkk), 0)::float8 as won_dkk
        from marts.dim_leads as l left join {OPP_BY_LEAD} as o using (lead_id)
        {w} group by 1, 2
    """)
    st.subheader("From lead to closed deal")
    if df.empty:
        st.info("No leads match the filters for your group.")
        return
    n = df.groupby("outcome")["leads"].sum().reindex(list(OUTCOMES), fill_value=0).astype(int)
    leads = int(n.sum())
    with_opp = leads - n["No opportunity"]
    closed = n["Closed won"] + n["Closed lost"]

    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Leads", f"{leads:,}")
    c2.metric("Got an opportunity", f"{with_opp:,}", f"{with_opp / leads:.0%} of leads", delta_color="off")
    c3.metric("Win rate", f"{n['Closed won'] / closed:.0%}" if closed else "-",
              f"{n['Closed won']:,} won of {closed:,} closed", delta_color="off")
    c4.metric("Won (DKK)", dkk(df["won_dkk"].sum()))

    pct = lambda part, whole: f"{part / whole:.0%}" if whole else "-"
    nodes = [
        ("Leads", leads, "#546e7a", f"<b>Leads</b><br>{leads:,}"),
        ("Opportunity", with_opp, "#1e88e5", f"<b>Got an opportunity</b><br>{with_opp:,} · {pct(with_opp, leads)}"),
        ("No opportunity", n["No opportunity"], OUTCOMES["No opportunity"],
         f"<b>No opportunity</b><br>{n['No opportunity']:,} · {pct(n['No opportunity'], leads)}"),
        ("Closed won", n["Closed won"], OUTCOMES["Closed won"],
         f"<b>Closed won</b><br>{n['Closed won']:,} · {pct(n['Closed won'], with_opp)}"),
        ("Closed lost", n["Closed lost"], OUTCOMES["Closed lost"],
         f"<b>Closed lost</b><br>{n['Closed lost']:,} · {pct(n['Closed lost'], with_opp)}"),
        ("Still open", n["Still open"], OUTCOMES["Still open"],
         f"<b>Still open</b><br>{n['Still open']:,} · {pct(n['Still open'], with_opp)}"),
    ]
    links = [(s, t) for s, t in [(0, 1), (0, 2), (1, 3), (1, 4), (1, 5)] if nodes[t][1] > 0]
    fig = go.Figure(go.Sankey(
        arrangement="snap",
        node=dict(label=[x[3] for x in nodes], color=[x[2] for x in nodes],
                  pad=28, thickness=26, line=dict(width=0), hovertemplate="%{label}<extra></extra>"),
        link=dict(source=[s for s, _ in links], target=[t for _, t in links],
                  value=[int(nodes[t][1]) for _, t in links],
                  color=[rgba(nodes[t][2], 0.35) for _, t in links],
                  hovertemplate="%{value:,} leads<extra></extra>"),
    ))
    fig.update_layout(height=430, margin=dict(l=8, r=8, t=8, b=8), font=dict(size=14))
    st.plotly_chart(fig, config={"displayModeBar": False})
    st.caption("Counts lead records (created in the period). A lead with several opportunities counts "
               "once: won if any was won, else still open if any is open, else lost.")

    band = st.selectbox("Drill into a band of the flow", ["—", "Got an opportunity"] + list(OUTCOMES),
                        key="flow_band")
    if band != "—":
        band_cond = ("o.lead_id is not null" if band == "Got an opportunity"
                     else f"{OUTCOME_SQL} = '{band}'")
        w_band = w + (" and " if w else "where ") + band_cond
        cols = "l.lead_id, l.country_code, l.lead_source, l.status, l.created_on, l.account_owner, l.opportunity_count"
        drill(f"leads · {band}",
              f"select l.full_name, l.email, {cols} from marts.dim_leads l left join {OPP_BY_LEAD} o using (lead_id) "
              f"{w_band} order by l.created_on desc limit 500",
              f"select {cols} from marts.dim_leads l left join {OPP_BY_LEAD} o using (lead_id) "
              f"{w_band} order by l.created_on desc limit 500")

    st.subheader("Outcome by lead source")
    mix = df.copy()
    mix["share"] = mix["leads"] / mix.groupby("lead_source")["leads"].transform("sum")
    won_share = mix[mix.outcome == "Closed won"].set_index("lead_source")["share"]
    order = won_share.reindex(mix["lead_source"].unique()).fillna(0).sort_values(ascending=False).index.tolist()
    mix["order"] = mix["outcome"].map({o: i for i, o in enumerate(OUTCOMES)})
    clickable(alt.Chart(mix).mark_bar().encode(
        y=alt.Y("lead_source:N", sort=order, title=None),
        x=alt.X("sum(leads):Q", stack="normalize", title="Share of the source's leads", axis=alt.Axis(format="%")),
        color=alt.Color("outcome:N", title="Outcome",
                        scale=alt.Scale(domain=list(OUTCOMES), range=list(OUTCOMES.values()))),
        order=alt.Order("order:Q"),
        tooltip=["lead_source", "outcome", "leads", alt.Tooltip("share:Q", format=".0%")],
    ).properties(height=34 * len(order)), "flow_source", "lead_source", "f_sources")
    st.caption("Sorted by share of leads won. Click a source to filter on it.")
    st.divider()


def render_pipeline():
    render_lead_flow()
    w = where(date="created_on", country="country_code", source="lead_source", rep="sales_owner")
    k = must(f"""
        select count(*) as opps,
               count(*) filter (where not is_closed) as open_opps,
               coalesce(sum(amount_dkk) filter (where is_won), 0)::float8 as won,
               coalesce(sum(amount_dkk) filter (where not is_closed), 0)::float8 as open_amount
        from marts.fct_opportunities {w}
    """).iloc[0]
    st.subheader("Opportunities created in the period")
    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Opportunities", f"{int(k.opps):,}")
    c2.metric("Open", f"{int(k.open_opps):,}")
    c3.metric("Won (DKK)", dkk(k.won))
    c4.metric("Open pipeline (DKK)", dkk(k.open_amount))

    stages = ["prospecting", "proposal", "negotiation", "closed_won", "closed_lost"]
    opp = must(f"""
        select stage, sales_owner, count(*) as opportunities, sum(amount_dkk)::float8 as amount_dkk
        from marts.fct_opportunities {w} group by 1, 2
    """)
    clickable(alt.Chart(opp).mark_bar().encode(
        x=alt.X("stage:N", sort=stages, title=None),
        y=alt.Y("sum(opportunities):Q", title="Opportunities"),
        color=alt.Color("sales_owner:N", title="Owner"),
        tooltip=["stage", "sales_owner", "opportunities", alt.Tooltip("amount_dkk:Q", format=",.0f")],
    ), "pipe_stage", "sales_owner", "f_reps")
    st.caption("Click a segment to filter on that sales rep.")

    cols = "opportunity_id, country_code, lead_source, sales_owner, stage, amount_dkk::float8 as amount_dkk, created_on, close_on"
    drill("opportunities",
          f"select opportunity_name, {cols} from marts.fct_opportunities {w} order by amount_dkk desc limit 500",
          f"select {cols} from marts.fct_opportunities {w} order by amount_dkk desc limit 500",
          "Opportunity names are hidden for your group (they contain people's surnames).")


# ------------------------------------------------------------------ sales team
TEAM_METRICS = {  # label -> (sql aggregate, format, colour scheme)
    "Won amount (DKK)": ("sum(won_amount_dkk)::float8", ",.0f", "blues"),
    "Deals won": ("sum(deals_won)::float8", ",.0f", "greens"),
    "Win rate": ("(sum(deals_won)::float8 / nullif(sum(deals_won) + sum(deals_lost), 0))", ".0%", "redyellowgreen"),
    "Opportunities created": ("sum(opportunities_created)::float8", ",.0f", "purples"),
    "Leads assigned": ("sum(leads_assigned)::float8", ",.0f", "oranges"),
}


def render_team():
    st.markdown(
        "Performance per sales rep. **Only the rep and the managers above them can see a rep's row**: "
        "a team manager sees their team, a director their managers' teams, the VP every rep "
        "(`seeds/sales_org.csv`, enforced by Postgres row-level security).")
    w = where(date="month", country="country_code", rep="sales_owner")
    metric = st.radio("Measure", list(TEAM_METRICS), horizontal=True, key="team_metric")
    agg, fmt, scheme = TEAM_METRICS[metric]
    grid = must(f"""
        select sales_owner, team_manager, sales_director, to_char(month, 'YYYY-MM') as month,
               {agg} as value,
               sum(deals_won)::float8 as deals_won, sum(deals_lost)::float8 as deals_lost,
               sum(won_amount_dkk)::float8 as won_amount_dkk
        from marts.rpt_sales_performance {w}
        group by 1, 2, 3, 4
    """)
    if grid.empty:
        st.info("No sales performance rows are visible to you with these filters.")
        return
    reps = grid.drop_duplicates("sales_owner").sort_values(["sales_director", "team_manager", "sales_owner"])
    teams = reps.groupby(["sales_director", "team_manager"])["sales_owner"].agg(", ".join).reset_index()
    st.caption("You can see: " + " · ".join(f"**{r.team_manager}**'s team ({r.sales_owner})" for r in teams.itertuples()))

    rep_order = reps["sales_owner"].tolist()
    st.subheader(f"{metric} per rep and month")
    pick = alt.selection_point(name="pick", fields=["sales_owner", "month"], on="click")
    heat = alt.Chart(grid).mark_rect(stroke="white", strokeWidth=1.5, cornerRadius=2).encode(
        x=alt.X("month:O", title=None, axis=alt.Axis(labelAngle=-45)),
        y=alt.Y("sales_owner:N", sort=rep_order, title=None),
        color=alt.Color("value:Q", title=metric, scale=alt.Scale(scheme=scheme),
                        legend=alt.Legend(format=fmt)),
        opacity=alt.condition(pick, alt.value(1.0), alt.value(0.5)),
        tooltip=["sales_owner", "team_manager", "month", alt.Tooltip("value:Q", title=metric, format=fmt),
                 alt.Tooltip("deals_won:Q", format=",.0f"), alt.Tooltip("deals_lost:Q", format=",.0f"),
                 alt.Tooltip("won_amount_dkk:Q", format=",.0f")],
    ).add_params(pick).properties(height=max(120, 34 * len(rep_order)))
    event = st.altair_chart(heat, key="team_heat", on_select="rerun", selection_mode="pick")
    st.caption("Click a cell to see that rep's deals in that month below.")

    left, right = st.columns(2)
    totals = grid.groupby(["sales_owner", "team_manager"], as_index=False)[
        ["deals_won", "deals_lost", "won_amount_dkk"]].sum()
    totals["win_rate"] = totals.deals_won / (totals.deals_won + totals.deals_lost).where(lambda x: x > 0)
    with left:
        st.subheader("Won amount per rep")
        clickable(alt.Chart(totals).mark_bar(cornerRadiusEnd=3).encode(
            y=alt.Y("sales_owner:N", sort="-x", title=None),
            x=alt.X("won_amount_dkk:Q", title="Won (DKK)"),
            color=alt.Color("team_manager:N", title="Team manager"),
            tooltip=["sales_owner", "team_manager", alt.Tooltip("won_amount_dkk:Q", format=",.0f"),
                     alt.Tooltip("win_rate:Q", format=".0%")],
        ), "team_bar", "sales_owner", "f_reps")
    with right:
        st.subheader("Per team")
        per_team = totals.groupby("team_manager", as_index=False)[["deals_won", "deals_lost", "won_amount_dkk"]].sum()
        closed = per_team.deals_won + per_team.deals_lost
        per_team["win_rate"] = (per_team.deals_won / closed.where(closed > 0)).map(
            lambda v: f"{v:.0%}" if pd.notna(v) else "-")
        per_team["won_amount_dkk"] = per_team.won_amount_dkk.map(dkk)
        per_team["reps"] = totals.groupby("team_manager")["sales_owner"].count().values
        st.dataframe(per_team[["team_manager", "reps", "deals_won", "deals_lost", "win_rate", "won_amount_dkk"]],
                     hide_index=True, width="stretch")

    points = (event.get("selection") or {}).get("pick") if event else None
    if points:
        rep, month = points[0].get("sales_owner"), points[0].get("month")
        start = f"{month}-01"
        end = (pd.Period(month, freq="M") + 1).strftime("%Y-%m-01")
        cols = ("opportunity_id, country_code, lead_source, stage, amount_dkk::float8 as amount_dkk, "
                "created_on, close_on")
        cond = (f"where sales_owner = {lit([rep])} and ((close_on >= date '{start}' and close_on < date '{end}' "
                f"and is_closed) or (created_on >= date '{start}' and created_on < date '{end}'))")
        st.markdown(f"**{rep} · {month}**: deals opened or closed that month")
        drill(f"{rep} · {month}",
              f"select opportunity_name, {cols} from marts.fct_opportunities {cond} order by close_on limit 500",
              f"select {cols} from marts.fct_opportunities {cond} order by close_on limit 500")


# ---------------------------------------------------------------------- funnel
def render_funnel():
    w = where(date="lead_month", country="country_code", source="lead_source")
    f = must(f"""
        select lead_source,
               sum(leads) as leads,
               sum(qualified_leads) as qualified,
               sum(leads_with_opportunity) as with_opportunity,
               sum(customers) as customers,
               sum(customer_revenue_dkk)::float8 as customer_revenue_dkk
        from marts.rpt_funnel_by_source {w}
        group by 1
        order by leads desc
    """)
    if f.empty:
        st.info("The funnel report has no rows for your group with these filters.")
        return
    total = f[["leads", "qualified", "with_opportunity", "customers"]].sum()
    left, right = st.columns(2)
    with left:
        st.subheader("Lead funnel (people, not lead records)")
        steps = pd.DataFrame({"step": total.index, "people": total.values})
        st.altair_chart(alt.Chart(steps).mark_bar(cornerRadiusEnd=3).encode(
            y=alt.Y("step:N", sort=list(total.index), title=None),
            x=alt.X("people:Q", title="People"),
            tooltip=["step", "people"],
        ))
    with right:
        st.subheader("Lead → customer rate by source")
        f["lead_to_customer"] = (f["customers"] / f["leads"]).round(3)
        clickable(alt.Chart(f).mark_bar(cornerRadiusEnd=3).encode(
            y=alt.Y("lead_source:N", sort="-x", title=None),
            x=alt.X("lead_to_customer:Q", title="Leads that became customers", axis=alt.Axis(format="%")),
            tooltip=["lead_source", "leads", "customers", alt.Tooltip("lead_to_customer:Q", format=".1%")],
        ), "funnel_source", "lead_source", "f_sources")
    drill("funnel rows (month × source × country)",
          f"select * from marts.rpt_funnel_by_source {w} order by lead_month desc, leads desc limit 500")


# --------------------------------------------------------------------- support
def render_support():
    w = where(date="opened_on", country="country_code", rep="account_owner", reason="category")
    k = must(f"""
        select count(*) as tickets,
               count(*) filter (where is_open) as open_tickets,
               percentile_cont(0.5) within group (order by resolution_hours)::float8 as median_hours,
               avg(satisfaction_score)::float8 as csat
        from marts.fct_support_tickets {w}
    """).iloc[0]
    if not k.tickets:
        st.info("No support tickets are visible to your group with these filters.")
        return
    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Tickets", f"{int(k.tickets):,}")
    c2.metric("Open now", f"{int(k.open_tickets):,}")
    c3.metric("Median time to resolve", f"{k.median_hours:.1f} h" if pd.notna(k.median_hours) else "-")
    c4.metric("Satisfaction (1-5)", f"{k.csat:.2f}" if pd.notna(k.csat) else "-")

    st.subheader("Tickets by month and reason")
    by_month = must(f"""
        select date_trunc('month', opened_on)::date as month, category, count(*) as tickets
        from marts.fct_support_tickets {w} group by 1, 2""")
    clickable(alt.Chart(by_month).mark_bar().encode(
        x=alt.X("yearmonth(month):T", title=None),
        y=alt.Y("sum(tickets):Q", title="Tickets"),
        color=alt.Color("category:N", title="Reason"),
        tooltip=["yearmonth(month):T", "category", "tickets"],
    ), "sup_month", "category", "f_reasons")

    left, right = st.columns(2)
    with left:
        st.subheader("Slow tickets make unhappy customers")
        cat = must(f"""
            select category, count(*) as tickets,
                   percentile_cont(0.5) within group (order by resolution_hours)::float8 as median_hours,
                   avg(satisfaction_score)::float8 as csat
            from marts.fct_support_tickets {w} group by 1""")
        bars = alt.Chart(cat).encode(
            y=alt.Y("category:N", sort="-x", title=None),
            x=alt.X("median_hours:Q", title="Median hours to resolve"),
            tooltip=["category", "tickets", alt.Tooltip("median_hours:Q", format=".1f"),
                     alt.Tooltip("csat:Q", format=".2f")],
        )
        st.altair_chart(
            bars.mark_bar(cornerRadiusEnd=4).encode(
                color=alt.Color("csat:Q", title="Satisfaction",
                                scale=alt.Scale(scheme="redyellowgreen", domain=[3, 5])))
            + bars.mark_text(align="left", dx=4).encode(text=alt.Text("csat:Q", format=".1f")))
        st.caption("Bar = how long the reason takes to resolve; colour and label = average satisfaction (1-5).")
    with right:
        st.subheader("Customers move to chat")
        ch = must(f"""
            select date_trunc('quarter', opened_on)::date as quarter, channel, count(*) as tickets
            from marts.fct_support_tickets {w} group by 1, 2""")
        st.altair_chart(alt.Chart(ch).mark_bar().encode(
            x=alt.X("yearquarter(quarter):O", title=None),
            y=alt.Y("sum(tickets):Q", stack="normalize", title="Share of tickets", axis=alt.Axis(format="%")),
            color=alt.Color("channel:N", title="Channel"),
            tooltip=["yearquarter(quarter):O", "channel", "tickets"],
        ))

    st.subheader("Agents")
    agents = must(f"""
        select agent, count(*) as tickets,
               round((percentile_cont(0.5) within group (order by resolution_hours))::numeric, 1)::float8 as median_hours,
               round(avg(satisfaction_score), 2)::float8 as satisfaction
        from marts.fct_support_tickets {w} group by 1 order by tickets desc""")
    st.dataframe(agents, hide_index=True, width="stretch")

    cols = ("ticket_id, opened_at, country_code, account_owner, channel, category, priority, agent, "
            "is_open, resolution_hours, satisfaction_score")
    drill("tickets",
          f"select {cols}, subject from marts.fct_support_tickets {w} order by opened_at desc limit 500",
          f"select {cols} from marts.fct_support_tickets {w} order by opened_at desc limit 500",
          "Ticket subjects are hidden for your group (free text that can hold names).")


# --------------------------------------------------------------- marketing ROI
def render_marketing():
    w = where(date="month", country="country_code", source="channel")
    by_ch = must(f"""
        select channel,
               sum(spend_dkk)::float8 as spend_dkk,
               sum(leads)::float8 as leads,
               sum(customers)::float8 as customers,
               sum(customer_revenue_dkk)::float8 as customer_revenue_dkk
        from marts.rpt_marketing_roi {w} group by 1
    """)
    if by_ch.empty:
        st.info("The marketing report has no rows for your group with these filters.")
        return
    spend, leads = by_ch.spend_dkk.sum(), by_ch.leads.sum()
    revenue = by_ch.customer_revenue_dkk.sum()
    c1, c2, c3, c4 = st.columns(4)
    c1.metric("Spend (DKK)", dkk(spend))
    c2.metric("Leads", f"{int(leads):,}")
    c3.metric("Cost per lead (DKK)", dkk(spend / leads) if leads else "-")
    c4.metric("Return on spend", f"{revenue / spend:.1f}x" if spend else "-")

    by_ch["cost_per_customer_dkk"] = (by_ch.spend_dkk / by_ch.customers.where(by_ch.customers > 0)).round(0)
    by_ch["return_on_spend"] = (by_ch.customer_revenue_dkk / by_ch.spend_dkk.where(by_ch.spend_dkk > 0)).round(2)

    left, right = st.columns(2)
    with left:
        st.subheader("Which channels pay back")
        paid = by_ch.dropna(subset=["cost_per_customer_dkk", "return_on_spend"])
        paid = paid[paid.return_on_spend > 0]
        bubbles = alt.Chart(paid).encode(
            x=alt.X("cost_per_customer_dkk:Q", title="Cost per customer (DKK)"),
            y=alt.Y("return_on_spend:Q", title="Customer revenue per DKK spent (log scale)",
                    scale=alt.Scale(type="log")),
            tooltip=["channel", alt.Tooltip("spend_dkk:Q", format=",.0f"), "customers",
                     alt.Tooltip("cost_per_customer_dkk:Q", format=",.0f"),
                     alt.Tooltip("return_on_spend:Q", format=".2f")],
        )
        breakeven = alt.Chart(pd.DataFrame({"y": [1]})).mark_rule(strokeDash=[4, 4], color="gray").encode(y="y:Q")
        st.altair_chart(
            breakeven
            + bubbles.mark_circle(opacity=0.75).encode(size=alt.Size("spend_dkk:Q", legend=None))
            + bubbles.mark_text(align="left", dx=12).encode(text="channel:N"))
        st.caption("Bubble size = spend. Above the dashed line, a channel's customers have already spent "
                   "more than it cost to win them. Click a channel in the spend chart to filter on it.")
    with right:
        st.subheader("Spend by month and channel")
        monthly = must(f"""
            select month, channel, sum(spend_dkk)::float8 as spend_dkk
            from marts.rpt_marketing_roi {w} group by 1, 2""")
        clickable(alt.Chart(monthly).mark_area().encode(
            x=alt.X("yearmonth(month):T", title=None),
            y=alt.Y("sum(spend_dkk):Q", title="Spend (DKK)"),
            color=alt.Color("channel:N", title="Channel"),
            tooltip=["yearmonth(month):T", "channel", alt.Tooltip("sum(spend_dkk):Q", format=",.0f")],
        ), "mkt_area", "channel", "f_sources")

    st.subheader("By channel")
    st.dataframe(by_ch.sort_values("spend_dkk", ascending=False), hide_index=True, width="stretch")
    drill("marketing rows (month × channel × country)",
          f"select * from marts.rpt_marketing_roi {w} order by month desc, spend_dkk desc limit 500")


# -------------------------------------------------------------- compare groups
COVERAGE = {
    "Customers": "select count(*) from marts.dim_customers",
    "Orders": "select count(*) from marts.fct_orders",
    "Opportunities": "select count(*) from marts.fct_opportunities",
    "Support tickets": "select count(*) from marts.fct_support_tickets",
    "Funnel leads": "select coalesce(sum(leads), 0) from marts.rpt_funnel_by_source",
    "Marketing spend": "select coalesce(sum(spend_dkk), 0) from marts.rpt_marketing_roi",
    "Sales performance": "select coalesce(sum(won_amount_dkk), 0) from marts.rpt_sales_performance",
}
COUNTRY_TABLES = ["dim_customers", "fct_orders", "fct_support_tickets",
                  "rpt_funnel_by_source", "rpt_marketing_roi"]
PII_PROBES = [  # column privileges are checked even when no rows come back
    "select email from marts.dim_customers limit 0",
    "select full_name from marts.dim_leads limit 0",
    "select opportunity_name from marts.fct_opportunities limit 0",
    "select subject from marts.fct_support_tickets limit 0",
]
GROUP_SIZES = pd.Series([g for g, _ in LOGINS.values()]).value_counts()


def login_label(login: str) -> str:
    group = LOGINS[login][0]
    return f"{group} · {login}" if GROUP_SIZES[group] > 1 else group


def profile(login: str, owners: set[str]) -> dict:
    """What `login` can actually query, and where that puts it on the two scales."""
    group = LOGINS[login][0]
    coverage = {name: probe(login, sql) for name, sql in COVERAGE.items()}
    countries = set()
    for t in COUNTRY_TABLES:
        status, value = probe(login, f"select string_agg(distinct country_code, ',') from marts.{t}")
        if status == "ok" and value:
            countries |= set(value.split(","))
    pii = any(probe(login, sql)[0] == "ok" for sql in PII_PROBES)
    layers = probe(login, "select 1 from staging.stg_customers limit 1")[0] == "ok"
    detail_rows = any(coverage[t][0] == "ok" for t in ["Customers", "Orders", "Opportunities", "Support tickets"])

    if login in owners or group in owners:
        reach = REACH[0]
    elif not countries:
        reach = None
    elif len(countries) == 1:
        reach = "One country"
    elif countries <= NORDICS:
        reach = "Nordics"
    elif countries <= EUROPE:
        reach = "Europe"
    else:
        reach = "All countries"
    detail = ("Source layers" if layers else "Personal data" if pii
              else "Detail rows" if detail_rows else "Totals only")
    return {"login": login, "group": group, "coverage": coverage, "countries": countries,
            "pii": pii, "reach": reach, "detail": detail}


def render_compare():
    st.markdown(
        "This tab compares **all logins side by side**: every number below comes from a query run "
        "as that login, so it shows what the security really lets through, not what the "
        "configuration says it should. The sidebar filters do not apply here."
    )
    status, owner_list = probe("demo_engineer", "select string_agg(role_name, ',') from security.owner_access")
    owners = set((owner_list or "").split(","))
    profiles = [profile(login, owners) for login in LOGINS]

    # --- 1. the map
    st.subheader("1 · Where each group sits")
    st.caption("Across: which rows a group sees. Up: how much detail. Darker cells mean more access. "
               "Each group is placed by what its demo login could query just now.")
    cells = pd.DataFrame([(r, d, i + j) for i, r in enumerate(REACH) for j, d in enumerate(DETAIL)],
                         columns=["reach", "detail", "level"])
    placed = (pd.DataFrame([p for p in profiles if p["reach"]])[["reach", "detail", "group"]]
              .groupby(["reach", "detail"])["group"].agg(lambda s: "\n".join(dict.fromkeys(s)))
              .reset_index(name="label"))
    x = alt.X("reach:O", sort=REACH, title="Which rows →", axis=alt.Axis(labelAngle=0, orient="bottom"))
    y = alt.Y("detail:O", sort=list(reversed(DETAIL)), title="How much detail →")
    heat = alt.Chart(cells).mark_rect(stroke="white", strokeWidth=3, cornerRadius=4).encode(
        x=x, y=y, color=alt.Color("level:Q", scale=alt.Scale(scheme="blues", domain=[-1, 11]), legend=None),
        tooltip=["reach", "detail"])
    labels = alt.Chart(placed).mark_text(lineBreak="\n", fontSize=13, fontWeight="bold").encode(
        x=x, y=y, text="label:N", tooltip=["reach", "detail", "label"])
    st.altair_chart((heat + labels).properties(height=400))

    # --- 2. coverage heatmap
    st.subheader("2 · How much of each table every group sees")
    st.caption("Share of all rows (spend and sales performance: of all DKK) the login gets back. "
               "⛔ = Postgres refuses the table.")
    totals = {name: probe("demo_engineer", sql)[1] for name, sql in COVERAGE.items()}
    grid = []
    for p in profiles:
        row_label = f"{login_label(p['login'])}  {'🔓' if p['pii'] else ''}"
        for name, (status, value) in p["coverage"].items():
            total = totals.get(name)
            share = float(value) / float(total) if status == "ok" and total else None
            grid.append({"group": row_label, "table": name, "share": share,
                         "label": "⛔" if status == "denied" else "n/a" if status != "ok"
                         else f"{share:.0%}" if share is not None else "0%"})
    grid = pd.DataFrame(grid)
    order = list(grid["group"].drop_duplicates())
    gx = alt.X("table:N", sort=list(COVERAGE), title=None, axis=alt.Axis(orient="top", labelAngle=0))
    gy = alt.Y("group:N", sort=order, title=None)
    base = alt.Chart(grid).mark_rect(stroke="white", strokeWidth=2, color="#eeeeee").encode(x=gx, y=gy)
    filled = alt.Chart(grid).transform_filter("datum.share != null").mark_rect(stroke="white", strokeWidth=2).encode(
        x=gx, y=gy, color=alt.Color("share:Q", scale=alt.Scale(scheme="blues", domain=[0, 1]),
                                    legend=alt.Legend(format="%", title="Share")),
        tooltip=["group", "table", alt.Tooltip("share:Q", format=".1%")])
    text = alt.Chart(grid).mark_text(fontSize=12).encode(
        x=gx, y=gy, text="label:N",
        color=alt.condition("datum.share > 0.55", alt.value("white"), alt.value("#333333")))
    st.altair_chart((base + filled + text).properties(height=32 * len(order)))
    st.caption("🔓 = the group can also read personal data.")

    # --- 3. one customer, every view
    st.subheader("3 · One customer, every view")
    status, ids = probe("demo_engineer", """
        select string_agg(customer_id || '|' || country_code || '|' || coalesce(account_owner, '-')
                          || '|' || round(lifetime_revenue_dkk), ',' order by lifetime_revenue_dkk desc)
        from (select * from marts.dim_customers order by lifetime_revenue_dkk desc limit 300) c""")
    if status != "ok" or not ids:
        st.info("No customers to pick from in this database.")
        return
    options = [o.split("|") for o in ids.split(",")]
    default = next((i for i, o in enumerate(options) if o[0] == "2321"), 0)
    pick = st.selectbox(
        "Customer (top 300 by revenue; picked without showing names)", options, index=default,
        format_func=lambda o: f"#{o[0]} · {o[1]} · owner {o[2]} · {int(float(o[3])):,} DKK")
    cid = int(pick[0])
    full = f"""select full_name, email, country_code, lifetime_revenue_dkk::float8 as revenue, account_owner
               from marts.dim_customers where customer_id = {cid}"""
    no_pii = f"""select null::text as full_name, null::text as email, country_code,
                        lifetime_revenue_dkk::float8 as revenue, account_owner
                 from marts.dim_customers where customer_id = {cid}"""
    views = []
    for login, (group, _) in LOGINS.items():
        df, err = query(login, db, full)
        pii = not err
        if err:
            df, err = query(login, db, no_pii)
        if err:
            outcome = "⛔ table refused"
        elif df.empty:
            outcome = "🚫 row filtered out"
        else:
            outcome = "✅ full record" if pii else "🔒 personal data hidden"
        rec = df.iloc[0] if df is not None and not df.empty else None
        t_status, t_count = probe(login, f"select count(*) from marts.fct_support_tickets where customer_id = {cid}")
        views.append({
            "group": group, "login": login, "what they get": outcome,
            "name": (rec.full_name if pii else "hidden") if rec is not None else "",
            "email": (rec.email if pii else "hidden") if rec is not None else "",
            "country": rec.country_code if rec is not None else "",
            "revenue (DKK)": dkk(rec.revenue) if rec is not None else "",
            "account owner": (rec.account_owner or "-") if rec is not None else "",
            "tickets visible": "⛔" if t_status == "denied" else f"{int(t_count):,}" if t_status == "ok" else "n/a",
        })
    views = pd.DataFrame(views)
    seen = views["what they get"].str.startswith(("✅", "🔒")).sum()
    named = views["what they get"].str.startswith("✅").sum()
    st.markdown(f"**{seen} of {len(views)}** logins see this customer at all; **{named}** see who it is.")
    colors = {"✅": "#d9f2d9", "🔒": "#fff4cc", "🚫": "#eeeeee", "⛔": "#fbd5d5"}
    st.dataframe(
        views.style.map(lambda v: f"background-color: {colors.get(v[:1], '')}", subset=["what they get"]),
        hide_index=True, width="stretch")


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
    "tickets": "select count(*) from marts.fct_support_tickets",
    "ticket text (PII)": "select count(subject) from marts.fct_support_tickets",
    "marketing ROI rows": "select count(*) from marts.rpt_marketing_roi",
    "reps in sales perf.": "select count(distinct sales_owner) from marts.rpt_sales_performance",
    "staging": "select count(*) from staging.stg_customers",
    "intermediate": "select count(*) from intermediate.int_leads_matched",
    "raw": "select count(*) from raw.raw_customers",
}


def render_access():
    st.markdown(
        "Every cell runs as that row's login. A number is what Postgres let through "
        "(row-level security decides how many rows); ⛔ means Postgres refused the query "
        "(no table, column or schema privilege); n/a means the table is not built in this database yet. "
        "The sidebar filters do not apply here."
    )
    grid = []
    for login, (group, _) in LOGINS.items():
        row = {"login": login, "group": group}
        for name, sql in CHECKS.items():
            status, value = probe(login, sql)
            row[name] = {"ok": f"{int(value or 0):,}", "denied": "⛔"}.get(status, "n/a")
        grid.append(row)
    st.dataframe(pd.DataFrame(grid), hide_index=True, width="stretch")

    st.subheader("The groups")
    st.dataframe(
        pd.DataFrame([{"group": g, "demo login": login, "may see": desc}
                      for login, (g, desc) in LOGINS.items()]),
        hide_index=True, width="stretch",
    )


section(sales, render_sales)
section(customers, render_customers)
section(pipeline, render_pipeline)
section(team, render_team)
section(funnel, render_funnel)
section(support, render_support)
section(marketing, render_marketing)
section(compare, render_compare)
section(access, render_access)
