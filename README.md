# BauAutomation

Automated L1/L1.5 triage for the file-loading pipeline. Replaces the red/green
relay: every FAILED load in `RAVEN.LOG_STAGE_ME_STATUS` is automatically
investigated (history, reloads, blast radius, known errors, past resolutions),
classified by Snowflake Cortex into a structured verdict, logged to an audit
table, surfaced on a Streamlit dashboard, and — once approved — posted to
Microsoft Teams as an Adaptive Card that tells the on-call senior whether it
can wait until London morning.

## Repo layout

```
snowflake/dcm/          DCM project: schema, views, stream, procs, tasks
snowflake/seeds/        starter known_errors + pipeline_owners CSVs
streamlit/              dashboard (Streamlit in Snowflake, Snowflake CLI deploy)
teams/                  webhook setup guide + card template (parked until approval)
docs/                   architecture and knowledge-authoring guide
```

## Deploy order

1. **Adjust for your environment** (checklist below).
2. Deploy the DCM project (or run definitions 01→05 in order in the target
   database — everything is CREATE OR ALTER / idempotent).
3. Load the seed CSVs into `TRIAGE.KNOWN_ERRORS` / `TRIAGE.PIPELINE_OWNERS`
   (COPY INTO or the Knowledge Base page).
4. `snow streamlit deploy` from `streamlit/` (set the warehouse in snowflake.yml).
5. Smoke test: insert a fake FAILED row into a copy of the log table, run
   `CALL TRIAGE.SP_PROCESS_NEW_ERRORS();` manually, check `TRIAGE_AUDIT`.
6. `ALTER TASK TRIAGE.TASK_BAU_TRIAGE RESUME;` and
   `ALTER TASK TRIAGE.TASK_BAU_HEARTBEAT RESUME;`
7. When the webhook is approved: `teams/workflow_setup.md`.

## Adjustment checklist (marked `TODO` in code)

- [ ] `02_source_views.sql`: VARIANT paths for `source_system_code`,
      `file_name`, `file_path` inside `PROCESS_PARAMETERS`, and the error
      extraction paths inside `PROCESS_RESULT`.
- [ ] `02_source_views.sql`: the `Status.txt` branch of the
      `BATCH_ACTION_NAME` CASE (arrived garbled — copy the exact REPLACE chain
      from the existing implementation).
- [ ] Database qualifiers: definitions assume `RAVEN`, `BATCH`, and `TRIAGE`
      are schemas in the same database; qualify if they live elsewhere.
- [ ] `TRIAGE_CONFIG.CORTEX_MODEL`: confirm the model is available in your
      region (`claude-sonnet-4-5` default; `mistral-large2` fallback), and
      whether cross-region inference is permitted.
- [ ] `streamlit/snowflake.yml`: query warehouse.
- [ ] Seed CSVs: real owners, contacts, SLAs.
- [ ] Grants: the task owner role needs SELECT on RAVEN/BATCH, full DML on
      TRIAGE, `SNOWFLAKE.CORTEX_USER` database role, and (later) USAGE on the
      notification integration. Dashboard users need SELECT on TRIAGE plus
      UPDATE on TRIAGE_AUDIT and INSERT on KNOWN_ERRORS/RUNBOOKS.

## Operating principles

- The stream is never recreated casually (offset reset = lost errors).
- Every stage fails safe: queue rows retry, LLM failures fall back to a raw
  alert, notify failures never kill the run.
- The dead-man switch watches the watcher.
- Teams is a config flag, not a dependency — the dashboard works from day 1.

See `docs/architecture.md` for the full design.
