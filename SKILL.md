---
name: okr-monthly
description: Generate a paste-ready OKR evidence pack for Talenta engineers — Copilot PR %, PR review time, weekly efficiency score, MLTC (DORA lead time), and Jira/Confluence evidence links per the "How to OKR" runbook. Use when the user asks to fill/update their OKR, collect OKR metrics or evidence, or runs /okr-monthly. `/okr-monthly <YYYY-MM | Qn-YYYY> <drive-folder>` fills every employee's OKR sheet in that Drive folder.
---

# okr-monthly

Collects the measurable Key Results from the [How to OKR runbook](https://jurnal.atlassian.net/wiki/spaces/TALDOC/pages/51129057466/How+to+OKR) and assembles a paste-ready evidence pack the engineer copies into their OKR worksheet (the purple **Current Value** and **Hyperlink** cells).

## Folder mode — `/okr-monthly <2026-11 | Q3-2026> <drive-folder-url-or-id>`

Fills every engineer's OKR sheet in the Drive folder given as the **second argument** (a
`drive.google.com/drive/folders/<id>` URL or bare id; top level AND subfolders; never stored in
config - ask if missing). The AI runs everything; engineers only review the finished sheet.
INTERNAL: these are other people's performance numbers - keep names out
of chat (use file id + level). Run the steps **strictly in this order**; do not start a step
before the previous one has finished.

Period: `Q3-2026` = Month-1 July, Month-2 August, Month-3 September (calendar quarters: Q1 Jan-Mar,
Q2 Apr-Jun, Q3 Jul-Sep, Q4 Oct-Dec). `2026-11` = that one month in its Month-N column. A month that
has not finished is skipped unless `--include-partial`. The sheet's "Period" cell is ignored.
`RUN=/tmp/okr-run/<label>-<HHMM>` holds everything below; delete `$RUN/ctx` and `$RUN/cache` at the end.

**STEP 0 - Discover and read.** List the folder recursively (Drive `search_files`, follow
`nextPageToken` and every subfolder; keep `application/vnd.google-apps.spreadsheet`). For each sheet
`get_values` `ALL!A1:N60` (tab name from `get_spreadsheet`) into `$RUN/sheets/<file_id>.json` =
`{"id","title","sheet","values"}`. B1 must be the `Your Name` header and **B2 is the engineer's name**;
the `[L#]` tag in the title is the level.

**Tech-debt registry (teams that set `techdebt_registry` in `okr-config.yml`, e.g. MC).** Also in STEP 0,
read that team sheet once with `get_values` (`spreadsheet_id` + `range` from the config; `{yy}` `{yyyy}` `{q}`
in the range are the run quarter, e.g. Q4-2026 -> `'26Q4 Engineering Initiatives'`) and save it as
`$RUN/techdebt-<team>.json` = `{"values": [...]}`. The tech-debt row ("Register X tech debt / engineering
initiatives") is then filled from it, not from Jira labels: rows of the run quarter (its Target Quarter
column, e.g. `2026Q4`, or every row of a per-quarter tab) whose PIC names the engineer, WON'T FIX excluded; value `N registered (D done) in
2026Q4 registry`, scored N / target in the Initiatives text (e.g. Register 2), evidence = each item's Epic link.

**STEP 1 - user_context (per sheet, sequential, fast).** For each sheet:
`ruby user_context.rb "<B2 name>" --out=$RUN/ctx/<file_id>.json --verbose`. It resolves the Jira
account id once; every later script reads that file (`OKR_USER_CONTEXT`) and never looks the person up
again. Exit 3 (no single exact active Jira match) or 4 (token) = that sheet is skipped and reported.

**STEP 2 - MLTC dump (once per team for the whole quarter, all authors).**
Teams (`teams:` in `okr-config.yml`, e.g. TD = Talenta Integration, MC = Mekari Credit) have their own
boards, repos and deploy-pipeline patterns. Each sheet's team comes from its title tag (`title_tags`),
else `default_team`; `--team=X` forces one. For every team present in the folder:
`OKR_TEAM=<team> ruby okr_mltc.rb <quarter-start> <quarter-end> --dump=$RUN/mltc-<team>.json` (slow, run
in the background, wait for it), and pass `--mltc-dump=$RUN/mltc-{team}.json` to okr_fill.rb ({team} is
filled in per sheet). Nothing else walks the deploy history: each engineer's MLTC is a filter of their
team's file by author and month, so the AI never re-fetches it.

**STEP 3 - one agent per engineer (parallel).** Spawn one `Agent` per sheet in a single message.
Each agent runs only its own sheet:
`ruby okr_fill.rb <period> --sheets-dir=$RUN/sheets --only=<file_id> --user-context=$RUN/ctx/<file_id>.json
--mltc-dump=$RUN/mltc-{team}.json --techdebt-registry=$RUN/techdebt-{team}.json --run-dir=$RUN --verbose --log=$RUN/logs/<file_id8>.log --out=$RUN/plan-<file_id>.json`
and returns the table + counts, **never writes to Google, never edits code**. `--run-dir` shares the HTTP
cache and the coverage cache (one test run per repo, locked) between agents.

**STEP 4 - WRITE THE SHEET (every run, no approval step).** The sheet is updated on every run:
merge the per-engineer plans, then for each sheet write with `update_values` every cell whose status is
`new` or `overwrite`, and the
hyperlink cells (the plan already holds the final text per cell, all months accumulated; write only
the final entry per cell). `same` needs no write. **Never written, always reported:** `kept` cells (a person typed, changed or cleared the value: the
cell does not hold the script's own last write from the ledger, see below), `held` cells (a
zero that cannot be told apart from untracked, an efficiency FLOOR) and KRs with no
number. **Code coverage (row 15) is a team table**: every service of the sheet's team, read from the CI
pipeline logs (`ci_coverage.rb`) for each month; services whose CI prints no coverage are excluded
(listed in the note), never held or scored 0. The month value is `Mean X% (N services with CI
coverage)` plus one `| service | % |` line each; every engineer of a team gets the same table. The plan also holds `<kr>_achievement` cells for column K (% Achievement = average of the three monthly scores vs the targets in `okr-config.yml` `scoring:`; only when the run covers Month-1..3; K of the Final Score row is a sheet formula, never written). Write them like any other `new`/`overwrite` cell. Then create (or clear and refill) the tab `evidence_tab.title` (`update_spreadsheet` addSheet,
then `update_values` with `header` + `rows`): full, uncapped evidence per KR and month. A month still
in progress is written but marked `[YYYY-MM partial->date]` in the cell and `PARTIAL MONTH` in the
evidence tab. Finish by READING THE CELLS BACK (`get_values`) and report written / unchanged / held /
skipped per file id; if a read-back differs from what was written, say so. Then record what was written:
`ruby ledger.rb commit $RUN/plan-<file_id>.json` (only after the read-back matched).

**Person edits are never changed.** `~/.okr-monthly/ledger/<file_id>.json` holds the value the script last
wrote to each cell. `okr_fill.rb` plans a write only for a cell that is empty and was never written by the
script, or that still holds that exact value; a cell a person typed into, changed or cleared is `kept` and
is not written, with no flag to override it. The Hyperlink column is appended to only when it is empty,
holds the script's own text, or holds the template placeholder (`idp.mekari.io`, the PagerDuty dashboard
link, ...). Never write a `kept` cell by hand either; report it. To hand a cell back to the script, the lead
clears it in the sheet AND runs `ruby ledger.rb forget <file_id> <cell>` (or `adopt` to mark the current
value as script data). Show the table of what was
written, after writing, so each engineer can review the final result.

**Watching progress:** `tail -f $RUN/logs/*.log` (each line is `[time][file8] what is happening`).

Only PagerDuty (2 KRs) has no Jira/Confluence/Bitbucket source. Story points and carry-over need the
Jira Agile scope, CFR, AI usage and PR-feedback quality are not automated yet: they are listed as
manual or skipped, never guessed.
Single-person mode (the steps below) still works for the token owner; `OKR_PERSON=` runs any
collector for someone else.

## Step 1 — Resolve the period

`review_time.rb` and `efficiency.rb` **require an explicit start_date AND end_date**
(`2026-07-01 2026-09-30`) — they bucket by ISO week, so a defaulted period would
silently mis-attribute artifacts. Ask for both if the user gave only one.
The older collectors (`copilot.rb`, `evidence.rb`, `okr_mltc.rb`) still
accept a month (`2026-06`) or no argument (previous calendar month).
Confirm the resolved period back to the user in your first message.

## Step 1b — Resolve the level

L1, L2 and L3 have different targets and different scoring rules (L1 and L2 stop the
review clock at approve/reject; L3 also counts a comment). Pass `--level=L1|L2|L3`;
The default comes from `default_level` in `okr-config.yml` (L1 if unset); use the level the user names, otherwise omit the flag. L2 (efficiency target 3, review ≤ 2 days, MLTC ≤ 4 days) was read
from its own template and is now in `~/scripts/okr-monthly/okr-config.yml`. Any level
still absent from the config makes the scripts abort rather than borrow another
level's numbers. Ask the user which level they are on.

## Step 2 — Check credentials

Auth is **per service** — Atlassian now issues scoped tokens, one per product:

| Env var | Used for |
|---|---|
| `ATLASSIAN_EMAIL` | basic-auth username for all three |
| `ATLASSIAN_JIRA_TOKEN` | Jira |
| `ATLASSIAN_CONFLUENCE_TOKEN` | Confluence |
| `BITBUCKET_API_TOKEN` | Bitbucket |
| `ATLASSIAN_API_TOKEN` | fallback if a dedicated one is unset |

Two things that will otherwise waste a run (both verified 2026-09-09):

- **Scoped tokens are rejected by the site URL.** `https://jurnal.atlassian.net/rest/...`
  returns 401 for a ~192-char scoped token; it must go through the gateway
  (`https://api.atlassian.com/ex/jira/<cloud_id>/rest/...`). `~/scripts/okr-monthly/okr-config.yml`'s
  `jira.cloud_id` drives this — `common.rb` builds the right base automatically.
- **A token can authenticate and still lack scope.** A Confluence token may read
  `/rest/api/space` fine but return `401 "scope does not match"` on
  `/rest/api/search`, which kills the docs stream. `efficiency.rb` prints a loud
  banner and treats the score as a FLOOR instead of reporting a fake 0.

`ruby ~/scripts/okr-monthly/install.rb --doctor` checks both of the above plus every
stream's endpoint, and confirms the Jira and Bitbucket display names match (they
are compared against ONE name, so a mismatch silently drops artifacts). Run it
first whenever a stream reports an implausible zero.

Verify before launching anything:

```bash
source ~/.zshrc
cd ~/scripts/okr-monthly && ruby -r./common -e 'puts "jira: #{(http_get("#{JIRA_BASE}/rest/api/3/myself", nil, true)||{})["displayName"].inspect}";
puts "bitbucket: #{(http_get("https://api.bitbucket.org/2.0/user", nil, true)||{})["display_name"].inspect}";
puts "confluence: #{confluence_search("type = page", 1).nil? ? "NO SEARCH SCOPE" : "ok"}"'
```

Never paste a token into a file, a commit, or chat. If one is exposed, tell the user
to rotate it at https://id.atlassian.com/manage-profile/security/api-tokens.

## Step 3 — Run the collectors (in parallel, background)

All scripts live in `~/scripts/okr-monthly/` and take the same date args. Run all four as background Bash tasks, redirecting stdout to the scratchpad, e.g.:

All collectors live in **`~/scripts/okr-monthly/`** (moved there 2026-09-09; they read
`~/scripts/okr-monthly/okr-config.yml`, overridable with `OKR_CONFIG=`). `~/scripts/mltc.rb` is
the engineer's own standalone script and is NOT part of this set — the skill's port
is `okr_mltc.rb`.

```bash
S=~/scripts/okr-monthly
ruby $S/copilot.rb     <start> <end>                > <scratchpad>/okr-copilot.md      # L1 row 10
ruby $S/review_time.rb <start> <end> --level=<level> > <scratchpad>/okr-review-time.md  # row 11
ruby $S/efficiency.rb  <start> <end> --level=<level> > <scratchpad>/okr-efficiency.md   # row 12
ruby $S/okr_mltc.rb    <start> <end>                > <scratchpad>/okr-mltc.md         # L1 row 18
ruby $S/evidence.rb    <start> <end>                > <scratchpad>/okr-evidence.md
```

Shared flags on the new collectors: `--level=`, `--all` (whole team), `--repos=a,b`,
`--json`. `efficiency.rb` divides by a fixed 5 by default; `--prorate` divides a
partial first/last week by its in-period working days instead (`--strict-divider` is
now the default and accepted as a no-op). It also takes `--stop-events=a,b` (which
review events count as an artifact — default approve,reject,comment) and `--docs-fast`
(skip Confluence version history — undercounts a page edited across several weeks).

- `okr_mltc.rb` is the slow one (walks every production deploy in ~16 repos) — warn the user it can take several minutes.
- `review_time.rb` and `efficiency.rb` fetch PR activity per candidate PR; scanning all
  16 repos for a quarter takes a few minutes. `--all` is much slower — it inspects every
  PR's activity, not just yours.
- **KRs these scripts do NOT cover**: the two PagerDuty KRs, CFR and PR-feedback quality cannot be
  sourced from Jira/Confluence/Bitbucket (for Q4-2026 the lead set them to 100%), and the
  AI-assisted-review KR covers PRs only. Never invent a value for these — leave the ☐.
- Progress goes to stderr; a non-zero exit with a clear `abort` message usually means token scope or config — relay the message, don't retry blindly.
- `~/scripts/okr-monthly/okr-config.yml` (same folder) holds board id, repo lists, and JQL templates. If a section reports "query failed — adjust config", surface that to the user rather than editing silently.

## Step 4 — Assemble the evidence pack

When all four are done, write `okr-evidence-<YYYY-MM>.md` in the current working directory with this structure. Pull numbers/links from the script outputs; do NOT invent values. Where a KR is manual, keep the ☐ placeholder and its how-to link so the engineer can finish it.

```markdown
# OKR evidence pack — <Name> — <YYYY-MM>

> Paste each row's Current Value + evidence links into the purple cells of your
> OKR worksheet. Runbook: https://jurnal.atlassian.net/wiki/spaces/TALDOC/pages/51129057466

## Automated KRs
| Key Result | Current value (this month) | Evidence |
|---|---|---|
| Avg story points / sprint | <from sprint.md> | <sprint names + issue links> |
| Carry-over % | <from sprint.md> | |
| Bugs (major / minor) | <from sprint.md> | |
| Copilot PR % (full+partial) | <from copilot.md> | <PR links> |
| MLTC (median lead time) | <hours and ≈days from mltc.md> | CSV below for the MLTC Google Sheet |
| PIC initiatives (Epics done) | <count from evidence.md> | <epic links> |
| Tech debt registered/delivered | <count from evidence.md> | <issue links> |
| Production bugs (TBB) | <count from evidence.md> | <issue links> |
| Technical documentation | <count from evidence.md> | <page links> |

### MLTC CSV (paste via Data → Split text to columns)
<csv block from mltc.md>

## Manual KRs — complete these yourself
- ☐ MTTA/MTTR + ack rate (on-call): PagerDuty Integration Service dashboard, filter your on-call schedule
- ☐ Code coverage ≥90%: latest `make test` pipeline per service
- ☐ High-quality PR feedback: pick 2–3 Bitbucket comment threads
- ☐ AI in SDLC + sharing sessions: docs created with AI + https://jurnal.atlassian.net/wiki/spaces/TALDOC/pages/50995396633
- ☐ CFR on PIC initiatives: pipeline + RCA links if any deployment failed
```

## Step 5 — Report

Show the user: the headline numbers (avg SP, carry-over %, Copilot %, MLTC median, doc/epic counts), the path to the pack, and which manual checkboxes remain. If any KR looks off-target for the month (e.g. Copilot % below target), point it out neutrally — the point of monthly runs is catching drift early.
