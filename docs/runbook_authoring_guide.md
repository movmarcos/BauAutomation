# Writing knowledge the bot can use

**Known errors** are the fast path: an ILIKE pattern on the error text (and
optionally the dataset), a cause, a resolution, and whether it can wait until
morning. Keep patterns specific enough not to over-match ('%timeout%' is fine;
'%error%' is not).

**Runbooks** are markdown the LLM reads verbatim. Structure that works well:
symptoms → checks in order → fix → escalation contact. Keep each under ~500
words; the bot quotes the relevant part, humans read the rest.

**Resolution notes** on the dashboard are the cheapest knowledge of all - write
what actually fixed it, in one or two sentences. They are injected into future
triage prompts for the same fingerprint automatically.
