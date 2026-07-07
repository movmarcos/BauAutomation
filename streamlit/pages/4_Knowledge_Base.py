"""Knowledge base editor: this is how the bot learns from the seniors."""
import streamlit as st
from common import queries as q

st.set_page_config(page_title="Knowledge Base", layout="wide")
st.title("Knowledge Base")
st.caption("Every entry added here is used by the triage bot on the next matching error.")

tab1, tab2 = st.tabs(["Known errors", "Runbooks"])

with tab1:
    st.dataframe(q.session().sql(
        "SELECT * FROM TRIAGE.KNOWN_ERRORS WHERE ACTIVE ORDER BY KNOWN_ERROR_ID DESC"
    ).to_pandas(), use_container_width=True)
    with st.form("add_known_error", clear_on_submit=True):
        st.markdown("**Add a known error**")
        pattern = st.text_input("Error pattern (ILIKE)", placeholder="%connection timeout%")
        ds = st.text_input("Dataset pattern (ILIKE)", value="%")
        cause = st.text_area("Cause")
        resolution = st.text_area("Resolution")
        severity = st.selectbox("Default severity", ["LOW", "MEDIUM", "HIGH", "CRITICAL"], index=1)
        can_wait = st.checkbox("Can wait until business hours", value=True)
        if st.form_submit_button("Save") and pattern and cause:
            q.add_known_error(pattern, ds, cause, resolution, severity, can_wait)
            st.success("Saved - active immediately.")

with tab2:
    st.dataframe(q.session().sql(
        "SELECT RUNBOOK_ID, TITLE, TAGS, UPDATED_BY, UPDATED_AT "
        "FROM TRIAGE.RUNBOOKS ORDER BY UPDATED_AT DESC"
    ).to_pandas(), use_container_width=True)
    with st.form("add_runbook", clear_on_submit=True):
        st.markdown("**Add a runbook**")
        title = st.text_input("Title")
        tags = st.text_input("Tags (comma-separated)")
        content = st.text_area("Content (markdown)", height=250)
        if st.form_submit_button("Save") and title and content:
            q.add_runbook(title, content, tags)
            st.success("Saved.")
