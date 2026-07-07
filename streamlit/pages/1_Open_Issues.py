"""Open issue board: every case with its Cortex verdict and workflow buttons."""
import streamlit as st
from common import queries as q

st.set_page_config(page_title="Open Issues", layout="wide")
st.title("Open Issues")

user = st.session_state.get("user") or st.text_input("Your name (for the case log)", key="user")

issues = q.load_open_issues()
if len(issues) == 0:
    st.success("No open issues. The board is green.")
    st.stop()

sev = st.multiselect("Severity", ["CRITICAL", "HIGH", "MEDIUM", "LOW"],
                     default=["CRITICAL", "HIGH", "MEDIUM", "LOW"])
issues = issues[issues["SEVERITY"].isin(sev)]

for _, r in issues.iterrows():
    icon = q.SEVERITY_ICON.get(r["SEVERITY"], "⚪")
    wait = "can wait until morning" if r["CAN_WAIT"] else "ACT NOW"
    label = f"{icon} [{r['SEVERITY']}] {r['DATASET_NAME']} — {r['HEADLINE'] or (r['ERROR_MESSAGE'] or '')[:70]} ({wait})"
    with st.expander(label):
        c1, c2 = st.columns([3, 1])
        with c1:
            st.markdown(f"**Probable cause:** {r['PROBABLE_CAUSE'] or '—'}")
            st.markdown(f"**Recommended action:** {r['RECOMMENDED_ACTION'] or '—'}")
            st.markdown(
                f"COBID `{r['RAVEN_COBID']}` · batch action `{r['BATCH_ACTION_NAME']}` · "
                f"seen **{r['OCCURRENCE_COUNT']}x** · confidence {r['CONFIDENCE'] or 'n/a'} · "
                f"status **{r['STATUS']}**"
            )
            st.code((r["ERROR_MESSAGE"] or "")[:1500], language=None)
        with c2:
            st.page_link("pages/2_Issue_Detail.py", label="Full detail →")
            if r["STATUS"] == "NEW" and st.button("Acknowledge", key=f"ack{r['TRIAGE_ID']}",
                                                  disabled=not user):
                q.update_status(r["TRIAGE_ID"], "ACKNOWLEDGED", user)
                st.rerun()
            notes = st.text_input("Resolution notes", key=f"n{r['TRIAGE_ID']}",
                                  placeholder="What fixed it? Feeds the knowledge base.")
            if st.button("Resolve", key=f"res{r['TRIAGE_ID']}", disabled=not (user and notes)):
                q.update_status(r["TRIAGE_ID"], "RESOLVED", user, notes)
                st.rerun()
            if st.button("Suppress", key=f"sup{r['TRIAGE_ID']}"):
                q.update_status(r["TRIAGE_ID"], "SUPPRESSED", user or "unknown")
                st.rerun()
