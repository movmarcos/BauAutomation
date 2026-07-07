"""Trends: repeat offenders, volume by day, MTTR - the evidence pack."""
import streamlit as st
from common import queries as q

st.set_page_config(page_title="History & Trends", layout="wide")
st.title("History & Trends")

days = st.slider("Window (days)", 7, 90, 30)
df = q.load_trends(days)
if len(df) == 0:
    st.info("No triage history in this window yet.")
    st.stop()

st.subheader("Cases per day")
st.bar_chart(df.groupby("DAY")["CASES"].sum())

st.subheader("Repeat offenders")
top = (df.groupby("DATASET_NAME")[["CASES", "OCCURRENCES"]]
         .sum().sort_values("OCCURRENCES", ascending=False).head(15))
st.dataframe(top, use_container_width=True)

st.subheader("By severity")
st.dataframe(df.pivot_table(index="DATASET_NAME", columns="SEVERITY",
                            values="CASES", aggfunc="sum", fill_value=0),
             use_container_width=True)

mttr = df["MTTR_MIN"].dropna()
if len(mttr):
    st.metric("Avg time to resolve (min)", round(float(mttr.mean()), 1))

st.subheader("Triage pipeline runs")
st.dataframe(q.load_run_log(), use_container_width=True)
