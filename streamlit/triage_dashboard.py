"""BAU Triage - home page: pipeline health at a glance."""
import streamlit as st
from common import queries as q

st.set_page_config(page_title="BAU Triage", page_icon="🛠️", layout="wide")

st.title("BAU Automated Triage")
st.caption("Errors are investigated automatically. Red means the verdict is ready — not that someone needs to start from zero.")

issues = q.load_open_issues()
runs = q.load_run_log(1)

# ---- Heartbeat banner -------------------------------------------------------
if len(runs) and runs.iloc[0]["RUN_STATUS"] == "FAILED":
    st.error(f"Triage pipeline last run FAILED: {runs.iloc[0]['DETAILS']}")
hb = issues[issues["DATASET_NAME"] == "_TRIAGE_PIPELINE_"]
if len(hb):
    st.error("Dead-man switch: the triage pipeline itself is unhealthy. See Open Issues.")

# ---- KPIs -------------------------------------------------------------------
c1, c2, c3, c4 = st.columns(4)
c1.metric("Open cases", len(issues))
c2.metric("Critical / High", int((issues["SEVERITY"].isin(["CRITICAL", "HIGH"])).sum()))
c3.metric("Can wait until morning", int(issues["CAN_WAIT"].fillna(False).sum()))
c4.metric("Needs action now", int((~issues["CAN_WAIT"].fillna(False)).sum()))

st.divider()

# ---- Needs-action-now list --------------------------------------------------
urgent = issues[~issues["CAN_WAIT"].fillna(False)]
if len(urgent) == 0:
    st.success("Nothing needs a human right now. Everything open can wait until business hours.")
else:
    st.subheader("Needs action now")
    for _, r in urgent.iterrows():
        icon = q.SEVERITY_ICON.get(r["SEVERITY"], "⚪")
        with st.container(border=True):
            st.markdown(f"{icon} **{r['HEADLINE'] or r['ERROR_MESSAGE'][:80]}**")
            st.markdown(f"`{r['DATASET_NAME']}` · COBID {r['RAVEN_COBID']} · seen {r['OCCURRENCE_COUNT']}x")
            st.markdown(f"**Cause:** {r['PROBABLE_CAUSE'] or '—'}")
            st.markdown(f"**First step:** {r['RECOMMENDED_ACTION'] or '—'}")

st.page_link("pages/1_Open_Issues.py", label="Go to the full issue board →")
