# Gemini usage in the island

Both collapsed and expanded headers show Codex on the left and Antigravity on the
right (abbreviated `C.` and `A.` when collapsed): **weekly** quota remaining (green) above weekly time remaining (white),
both in percent. CPU/NPU connection controls sit below the token history card. Antigravity includes only Gemini;
when multiple Gemini weekly pools are present, the lowest remaining quota wins
and the reset time comes from that same pool. Missing values display `—`.

The collector reads T3's Antigravity profile directories and the provider's quota
API with the existing saved login. It does not launch Codex Desktop, start a model
turn, renew credentials, or change provider files. An expired Antigravity login
needs a new Antigravity turn in T3 before quota can refresh. A full weekly pool
with a synthetic reset time has unknown time remaining, rather than an invented
active weekly countdown. Quota is considered stale after five minutes but remains visible until a successful
replacement arrives. Failed or empty probes preserve the last successful quota
and its original reset time, including across app restarts. Fresh readings take
priority over stale readings from unavailable machines; if all are stale, the
most recently successful reading is shown. The tooltip reports its fetch time.

Every two minutes, alongside the existing usage refresh, the bundled Python 3
collector reads local Antigravity SQLite metadata and runs over the configured
usage SSH aliases. Request identifiers deduplicate step/generation metadata and
copied databases on each machine. Only Gemini records with actual timestamps are
exported; conversation text and credentials never leave the execution host.
Local display timezone determines the daily and hourly buckets. Standard provider
storage roots and `ANTIGRAVITY_DATA_DIR` are included. This is an internal provider
format and may need adjustment when Antigravity changes its storage schema.

All three charts add Gemini tokens to the corresponding bars: account 30 days,
session 30 days, and today by hour. Green identifies Codex, orange identifies
Antigravity; light shades identify local and dark shades remote histories.
The Codex account API has no machine breakdown, so its account segment remains
one green total. Gemini's account-row contribution is the **available synchronized
history**, not an official account-wide total. Cross-machine copies cannot be
deduplicated from exported aggregate records; do not configure mirrors of the
same conversation store as independent machines.

The last history snapshot is cached in `gemini-usage.json` under the existing
application support directory. Failed or partial history reads preserve the last
successful history. The chart tooltip reports refresh errors and coverage.

Verification: `python3 Tests/gemini_usage_test.py` and
`swift test --filter 'GeminiUsageTests|AgentsGridRightSlotTests|UsagePercentageTests'`.
