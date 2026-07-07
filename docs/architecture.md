# Architecture

```
RAVEN.LOG_STAGE_ME_STATUS ──stream──▶ ERROR_QUEUE (persistent)
                                          │  TASK_BAU_TRIAGE (5 min, serverless)
                                          ▼
                                   SP_PROCESS_NEW_ERRORS
                                          │
              ┌───────────────────────────┼──────────────────────────┐
              ▼                           ▼                          ▼
       fingerprint dedup           SP_ENRICH_ERROR             storm guard
       (suppress window)        history / reloads /         (skip LLM > N)
                                blast radius / owners /
                                known errors / runbooks
                                          │
                                          ▼
                                   SP_TRIAGE_ERROR
                              Cortex COMPLETE → JSON verdict
                              (rule-based fallback on failure)
                                          │
                                          ▼
                                    TRIAGE_AUDIT ◀──── status writes from Streamlit
                                     │        │
                          Streamlit dashboard  SP_NOTIFY_TEAMS (gated by config)
```

## Reliability decisions
- **Queue between stream and processing.** The stream offset advances on the
  queue INSERT commit; processing failures leave rows PENDING and they are
  retried next run. No error can be lost between stages.
- **Per-row exception handling.** One malformed row marks itself ERROR and the
  run continues.
- **LLM fallback.** If Cortex fails or returns garbage, a rule-based HIGH
  verdict is written and the alert still goes out. Never trade the alert for
  the summary.
- **Dead-man switch.** TASK_BAU_HEARTBEAT alerts when the main task stops
  logging successes or the queue backs up - a silent monitor is worse than none.
- **Storm guard.** Above MAX_LLM_ERRORS_PER_RUN, cases are audited without LLM
  calls: cheap, and nobody needs 200 essays during an incident.
- **Dedup by fingerprint.** Same dataset + same normalised error inside the
  suppress window increments a counter instead of spamming.
- **Teams is optional.** TEAMS_ENABLED=FALSE runs the entire pipeline with the
  dashboard as the notification surface; flipping the flag needs no redeploy.

## The learning loop
Novel error → senior resolves it → writes resolution notes in the dashboard →
adds a known-error/runbook entry → the next occurrence is triaged automatically
with that knowledge. `similar_resolved_cases` in the enrichment also feeds past
resolutions straight into the prompt even before a formal runbook exists.

## v2 candidates
- Cortex Search service over RUNBOOKS for semantic retrieval (replace ILIKE).
- Safe auto-remediation allowlist (e.g. trigger a reload for known-transient errors).
- Region-aware routing to different Teams channels via PIPELINE_OWNERS.REGION.
