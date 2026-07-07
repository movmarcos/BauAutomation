"""Deep dive on one case: full enrichment context and raw Cortex verdict."""
import streamlit as st
from common import queries as q

st.set_page_config(page_title="Issue Detail", layout="wide")
st.title("Issue Detail")

issues = q.load_open_issues()
if len(issues) == 0:
    st.info("No open issues to inspect.")
    st.stop()

options = {
    f"#{r.TRIAGE_ID} [{r.SEVERITY}] {r.DATASET_NAME} - {(r.HEADLINE or '')[:60]}": r.TRIAGE_ID
    for r in issues.itertuples()
}
choice = st.selectbox("Select a case", list(options.keys()))
row = q.load_issue(options[choice])
if row is None:
    st.stop()

c1, c2, c3, c4 = st.columns(4)
c1.metric("Severity", row["SEVERITY"])
c2.metric("Confidence", f"{row['CONFIDENCE']}" if row["CONFIDENCE"] is not None else "n/a")
c3.metric("Occurrences", int(row["OCCURRENCE_COUNT"]))
c4.metric("Can wait", "Yes" if row["CAN_WAIT"] else "NO")

st.subheader("Cortex verdict")
st.code(q.pretty_json(row["VERDICT"]), language="json")

st.subheader("Enrichment context (what the bot investigated)")
st.code(q.pretty_json(row["ENRICHMENT"]), language="json")

st.subheader(f"Load history — {row['DATASET_NAME']}")
hist = q.load_dataset_history(row["DATASET_NAME"])
if len(hist):
    st.dataframe(hist, use_container_width=True)
    ok = hist[hist["PROCESS_STATUS"] == "SUCCESS"]
    if len(ok):
        st.bar_chart(ok.set_index("START_TIMESTAMP")["DURATION_SEC"])
