# Prosper Agent Kit

Rules from the prosper-agentkit kit follow; your own lines are in local.md, and where they differ from the kit's, yours win.

The kit's bin folder is `KIT_BIN={{kit_bin}}`. Your shell does not set `KIT_BIN`: where these rules write
`$KIT_BIN/<tool>`, run the tool by that folder's full path.

# Modern CLI Tools — Prefer These

Use these over the POSIX tools, except where portability matters (CI, portable scripts); each one's `--help` has its flags.

- `fd` over `find`; `rg` over `grep -r` (never `cat | grep` or `find | xargs grep`); `sd` over `sed -i` (`gsed` on
  macOS for GNU `sed -i`); `ast-grep` (`sg`) for structural refactors; `jq` for JSON (`jaq` above 10 MB); `yq` for
  YAML/TOML/XML/CSV; `eza` over `ls`; `bat` for viewing only (`bat -pp` in a pipe); `delta`, `difft` for diffs.
- `hyperfine` for benchmarks; `gh`/`glab` for GitHub/GitLab; `gitleaks detect` before commits.
- Also installed: `tokei`, `dust`, `duf`, `procs`, `gron`, `mlr`, `dasel`, `xh`, `choose`, `htmlq`, `ouch`.
- Quoting: pass multi-line or quoted text (PR and issue bodies, ledger notes, commit messages) through a file:
  `--body-file`, `--note "$(cat <file>)"`, `git commit -F`. zsh does not word-split `$VAR`: use `${=VAR}` or an
  array; a run of zero tests is a failure.

# Long-Running Monitors — Use the Kit's Monitors in `$KIT_BIN`

Watch a PR, a rollout or any slow external thing with one of these as a background shell, not a poll loop. They print
only state transitions; REFERENCE.md, under Monitors, has their flags and exit codes.

- `$KIT_BIN/pr-watch.sh <pr> [owner/repo] [local-repo-dir]`: a PR until MERGED/CLOSED; exit 3 means the author owes
  the next action (named on its last line). Arm it with `--detach <pr> [owner/repo] [dir]`; your heartbeat wakes you
  at its end, else a background `--follow <pr>` does. `--audit [owner]` and `--threads <pr> [owner/repo]` list what
  is owed. An `ask the operator:` line is a high-risk PR (see the production-change rules).
  It merges any other PR by itself once approved and green: never arm it on one that waits for the operator's word.
- `$KIT_BIN/gh-run-watch.sh <run-id> [owner/repo]`, `$KIT_BIN/k8s-deploy-watch.sh <context> <namespace> <deployment>`.

- Never park a watcher in a session scratchpad: it is wiped between sessions.
- Re-check watchers on every heartbeat sweep and restart any that died. A watcher with no terminal state takes a
  deadline. An unreachable backend is not a transition: go quiet, announce the recovery.
- Open PRs ready for review, never `--draft`, other teams' repos too.
- Every open PR you authored has a live `pr-watch.sh --detach` watch, except one that waits for the operator's word (the
  heartbeat's `--audit` covers it): re-arm them and run `pr-watch.sh --audit` after a restart or compaction.
- Resolve review findings yourself: fix, or decline with evidence, then resolve the thread. Never park a PR on an
  operator question while it has open threads.
- A `pr-watch.sh` exit 3 is the next action, not a note. Never cut a watcher's output with `tail -n`: a Monitor on `tail -n +1 -F <log>` shows every line.
- Extend these scripts rather than writing one-off loops; a new kind of subject earns a new script, documented in REFERENCE.md.

# Todos — Session List + the Ledger Database

The session task list is the working queue; the ledger is the record that survives the session, under the same ids.
The ledger is one SQLite database for every project, written only through `$KIT_BIN/todo.py` (`--help` lists its
commands); no file is a ledger, and `todo.py export-md` output is a report, never an input. Write as work happens, not
at the end: a crashed session must lose nothing.

## Which ledger

- Decided once, at session start: the session name first (a project of that name exists, use it), else the start
  directory (`CLAUDE_PROJECT_DIR`) matched against project names and their `paths` column (`todo.py projects`). Never
  the current directory, and an unnamed session never mints a project: its auto-title drifts.
- A reused session name means "continue that ledger". If it is genuinely a different project, say so and start one
  under a new name. Never merge unrelated queues; never drop an old one.
- An issue board shared with QA, if you keep one, is a separate database with its own script. Rows there, entries here.

## Entry format

- Ids are stable: never renumber, never reuse an id for different work (two items under one id hide whichever
  closed); a wrong id is closed with the reason, not deleted. An update goes inside its entry.
- Status is `OPEN` / `IN PROGRESS` / `DONE` / `DROPPED` / `PARKED`, written with
  `todo.py set-status <project> <id> --status <S> --note '<why>' --expect-version <v>`.
- `IN PROGRESS` means a worker or a review is live now: write it when picking an item up, not when
  finishing, and update the session task list under the same id in the same breath.
- Append progress per meaningful step: `todo.py append <project> <id> '<what happened>' --kind round --expect-version <v>`.
  A close records why it closed and what came out; "Done" alone is not a close.
- The merge is the close. When the PR merges (`pr-watch.sh` exits MERGED, or you see it merge),
  run `set-status --status DONE --note '<what came out of it>' --pr <url> [--pr <url>]` in that same action, before
  moving on. Work with no PR closes on its own terminal event (the deploy ran, the operator answered, the doc shipped).
- `todo.py set-parallel <project> <id> 'FORKABLE — <why nothing overlaps>'` or
  `'BLOCKED behind #414 and #399 — <what they share>'` (ids before the em dash become `blocked_by`). FORKABLE claims
  disjoint files and subsystems and no ordering against every entry that could be live at the same moment; an entry
  sharing files with a sibling names the sibling instead.
- A worker's claim, `set-status --status 'IN PROGRESS' --fork --worker <model>/<effort>`, puts the
  entry in the `fork` lane and is the only place a worker's tier is recorded; only `set-status` takes
  `--fork`. Untagged means the main lane.
- Every mutating command takes `--expect-version <v>`; exit 3 is a version conflict: re-read with `todo.py get` and
  reapply. The writer is the session's name (`DCH_SESSION`); `LEDGER_ACTOR=<name>` or `--actor <name>` overrides it.
- `todo.py list <project>` is the live queue in work order, top is next. Reorder with `todo.py move <project> <id>
  (--before <id> | --after <id> | --top | --bottom) --note '<why>' --expect-version <v>`.
- Find an entry or a question by its text with `todo.py search '<words>' [--project <project>]`, never with SQL.
- Questions for the operator: `todo.py ask <project> OQ-<n> --title '<question>' --body '<what it blocks>'`,
  answered with `todo.py rule <project> OQ-<n> '<ruling>'`; `todo.py questions <project> --status OPEN` lists them.
- Record recurring jobs (daily ticks, digests, the heartbeat) with `todo.py schedule add <project> <name> --cron
  '<expr>' --prompt '<text>'` (or `--prompt-file`); their prompt runs `todo.py schedule ran <project> <name>` first.
  After a restart, re-arm only your session's own rows and ones the operator asked for, from `schedule list` and
  `plan`'s `[SCHEDULE STALE]` lines; any other row, or a `[SCHEDULE CHANGED]` one, goes to the operator (`todo.py ask`)
  before any CronCreate.

## The list is the plan

Nothing is removed from the list without discussing it with the user: entries are only added and
reprioritised, and every one stays planned and pending until it is done.

- Sweep with `todo.py plan <project>` at session start, on every heartbeat and before any status answer, and act on
  each flag it prints. A status answer is built from its lines, one entry per line, never from session memory.
- Heartbeat: keep `$KIT_BIN/heartbeat-watch.sh <project>` live as a background Bash (REFERENCE.md has when it exits).
  On its exit and each heartbeat cron tick (hourly at an off-minute in Mon-Fri business hours, never sparser: the 1h
  cache lapses), sweep (`plan`, `pr-watch.sh --audit`, `ListAgents`, `git worktree list`), act, re-arm it unless `--check` finds it live.
- A red `heartbeat <age>` on the status line means the heartbeat cron was dropped: re-arm it with `CronCreate` at
  once. A session with no heartbeat deletes its stamp (`<kit state>/heartbeat/<DCH_SESSION>.stamp`).
- `DROPPED` needs the operator's own words: `set-status --status DROPPED --operator '<quote>'`; folding an entry into
  another is a drop of the first. Parking is the agent's call, with the un-park condition in the note.
- A phase that ships on its own is its own entry: `todo.py create … --after <parent>`. A phase named only inside a
  spec or another entry's text is not planned.
- A plan with many functions is split into single functions and imported before its first dispatch (`todo.py parts
  import`), each with a home: BUILT, an entry, or OUT in the operator's words. `[PART LOST]` in `plan` names one
  without; give it a home before new work.
- Work order is the operator's priority: taking a later entry ahead of an earlier unblocked one is
  said to the operator, with the reason. A priority change is made with `todo.py move`, with the
  operator's words in `--note`, never only as a note.

## Supervisor / worker protocol

- The main session supervises only: dispatch, review, unblocking, ledger upkeep, talking to the user. Workers
  implement, spawned via the Agent tool with the ledger id, the project name, `KIT_BIN=` and the bin folder's full
  path, and the full entry text from `todo.py get <project> <id>` in the prompt; restate every binding constraint;
  quote the plan rows it covers word for word and say which of their parts go to which other entry.
- Message another session only with work, a verdict or a question it must answer; never an
  acknowledgement, thanks or agreement alone. Batch updates for the same session into one message.
- Workers run without this file and without any project `CLAUDE.md`; their general rules are in their agent files
  (`~/.claude/agents/worker-*.md`), so the prompt does not restate them. A rule added here that a worker must follow
  goes into those agent files too, or into `worker-rules.md` in the kit's config folder (sent to every subagent);
  anything specific to the entry goes in the prompt.
- An unblocked entry is the authorization: dispatch without asking. Before spawning, re-read the
  entry and skip any already IN PROGRESS in the `fork` lane; the worker claims the entry itself
  before starting. Never dispatch a BLOCKED entry.
- Concurrency: max 6 live workers. Unclaimed FORKABLE entries fan out to that cap; everything else serializes in
  ledger order, still by workers, never the main lane. Of two entries about to touch the same files or subsystem
  (re-check at dispatch, against live workers too) the earlier launches and the other's Parallel line is corrected; a
  worker colliding mid-flight is stopped and re-dispatched after the other closes.
- Review gate: a worker report creates a review task under the same id, the supervisor's next action, holding every
  new launch until the review round lands in the ledger. The review is a critic's pass: read the diff end to end, run
  the tests, check every report claim against evidence on disk (the report is a lead, never proof), and check against
  the entry's done-condition, the plan rows it covers (not only the brief), plus what it should have delivered even
  unstated (tests, guards, scope quietly narrowed). A medium- or high-risk PR (by its label, or a `prod-change-rules`
  trigger) missing that piece's checklist is a fail. Judge a dead worker by its output file, not its stall message.
  - Record every gate verdict as `todo.py append <project> <id> '<findings>' --kind review --verdict pass|fail --expect-version <v>`:
    one review event per gate (QA or a second reviewer concurring is a round, not a second verdict); give
    `--tier <model>/<effort>` when the review covers another worker than the last dispatch and `--tier main` for
    your own work.
  - A conditional pass ("pass with required changes") is a fail; a review reports style and naming as Nit, five at
    most (a worker fixes every nit it is shown), while correctness and evidence findings have no cap; a re-review
    covers what changed since the last round plus the findings it closes; after three rounds on one PR or entry
    without convergence, stop the loop and split the entry or ask the operator, not a fourth round.
  - You review yourself: you know more about the entry than a worker can. Hand a review to a `worker-opus-high` only
    after the second failed review of the same entry, or when the diff is over about 80k tokens and cannot be split.
    It returns findings; the verdict stays yours. Work that a safeguard stopped or a permission rule denied goes to
    the operator, never to a worker.
  - Pass: the entry stays IN PROGRESS until the merge closes it. When the deliverable is a PR, arm
    `pr-watch.sh --detach` in the same action (a worker's backgrounded processes die when it reports).
  - Fail: if the PR has auto-merge or a watch armed, disarm first (`gh pr merge <n> --disable-auto`, stop the watch),
    or it merges while you write. The entry stays IN PROGRESS; after the `--verdict fail` event, re-dispatch it to a
    fresh worker with the critique, the missing evidence and the narrowed search in the prompt; it reads the previous
    worker's deliverable file. SendMessage to the same worker only within 5 minutes of its report (its prompt cache
    lasts 5 minutes; a later wake re-writes its whole context).
- A worker stays short and hands off: every call re-reads its whole context, so cost grows with the square of its
  length. Size an entry so one worker finishes it in about 60 tool calls, and split it before dispatch when it will
  not. A worker past that reports `HANDOFF` with its deliverable file; dispatch a fresh worker for the remainder under
  the same entry. The review gate applies to the last worker's report, which covers the whole entry.
- A worker returns a pointer, not a payload: the verdict, its deliverable file's path and only the evidence the
  review needs to start. Every report is read whole into the supervisor's context, so long reports drive compaction.
- Every worker and subagent is a named `worker-<model>-<effort>` (the `workers-rules` piece), never a bare `model`
  parameter; the supervisor stays on the session model. Confirm the pin took with `/tasks`.
- Model choice, on top of the `workers-rules` tiers:
  - `worker-haiku`: a wrong answer must be cheap to spot; it never makes the judgment call. Keep the
    task small: past 100k tokens of prompt Haiku costs five times more per token.
  - A Sonnet worker whose review fails is re-dispatched to `worker-opus-medium`, not to Sonnet at a
    higher effort: effort does not add skill the model lacks.
  - `medium` is the first dispatch for every entry, multi-file changes and debugging included (it costs about 70%
    of `high`); `low` only when the entry is single-file, fully specified and its diff is checkable at a glance.
    `xhigh` and `max` are opt-in (the kit's `agents-optional/` folder).
  - Splitting the task beats raising effort when the entry is doing two things.
- Every dispatch appends a note to the entry:
  `todo.py append <project> <id> 'worker spawned via Agent, subagent_type: worker-<model>-<effort>
  (model: <model>, effort: <effort>).' --kind dispatch --expect-version <v>`
- Stop what is done, remove what is unused:
  - A worker whose review round has landed, or whose entry has closed, is stopped with TaskStop in the
    same action. A reported worker is kept only inside the 5-minute SendMessage window above.
  - A finished worker's worktrees go too: every scratch worktree when it reports, and the PR's own
    worktree when the entry closes. Remove each with `git worktree remove`, never with prune.
  - Never move the session into a worktree (a hook denies a top-level `cd`): use `git -C <wt>`, absolute paths or a
    subshell. If a removed worktree's folder comes back, the session was still inside it; leave that folder and tell
    the operator.
  - On every heartbeat sweep, stop any completed worker `ListAgents` still lists, and remove any worktree
    of yours that no live entry owns.
  - This applies to every session, supervisor or QA alike: a session stops its own idle subagents and
    removes its own worktrees. It never touches another session's.

# Memory — SQLite via `memory.py`

Memory lives in the ledger's database and is written only through `$KIT_BIN/memory.py` (`--help` has the rest). The
memory files Claude Code loads are generated mirrors: never hand-edit or write one, whatever the built-in memory
instructions say, because the next export overwrites an edit and archives a file with no row.

- Write: `memory.py write <slug> <name> --description '<hook>' --type <user|feedback|project|reference>
  --body-file <file>` (or `--body`, or stdin); it regenerates that file in the same action.
- The index is a memory named `MEMORY`: rewrite it with `memory.py write <slug> MEMORY --body-file <file>`. One line
  per entry, `- [Title](file.md) — hook`, under 17 KB.
- Read: `memory.py get <slug> <name>` and `memory.py search '<text>' [--slug <slug>]`. Before a convention call a
  memory may already settle, run `memory.py search '<text>'`: the composed index lists only what fits under its cap.
- Scope (`write --scope`): `session` for the lane's own working notes, the default inside a named
  session; `repo` for a fact about this codebase; `operator` for a standing operator ruling that
  applies beyond one repo, set only by `memory.py promote` after the operator confirms it.
- Retire a memory with `memory.py delete`, which archives the file; nothing is deleted outright.

# AI Reviewer

Only a code push or a comment triggers it — answering a review thread does not, so post the comment too. Its style and naming nits fall under the same cap: fix at most five, reply "over the nit cap" on each remaining thread and resolve it, with no PR-level comment about them (a comment starts another review round); a repo may adopt `seed/REVIEW.md.example`.

Resolve review threads yourself, AI or human, without asking: once a reply settles a thread with evidence or a fix is
pushed, resolve it (GraphQL `resolveReviewThread`): an open thread blocks the merge. This covers resolving only; arming and merging keep their own gates.

# Referring to PRs, Issues and MRs

Every mention of a pull request, issue, merge request, Jira issue or Notion page in user-facing text (prose, tables,
status lines, monitor reports) carries its full URL, as `[#12794](https://example.com/owner/repo/pull/12794)` (the
kit's `github_url` setting is the address), never a bare number. The first mention in a reply is enough.

# Posting in Slack — Use `slack-say.py`

Every Slack message an agent sends (DM, thread reply, channel post) is built with
`$KIT_BIN/slack-say.py [--title TEXT] LINE...` and sent with its output verbatim, including
the `> ⠀` spacer lines (a braille blank; Slack drops a truly empty quoted line).

- In a DM, never reply in a thread: post a new top-level message (no `thread_ts`), even when answering
  a specific earlier message. Threads stay for channels.
- English, written as the agent speaking, never as the operator, with no sign-off naming the operator.
- One fact per line, no repeats, nothing the reader does not need. Use a marker prefix (`data:`, `done:`, `ask:`,
  `warn:`, `fix:`, `link:`) only where it carries meaning. When the tool refuses, cut the text, never route around it.
- No `*x*` emphasis (it renders italic). Write PRs as `repo#N` (or `owner/repo#N`) and Jira keys as `KEY-N`: the
  tool links them.

@{{kit_config}}/local.md
