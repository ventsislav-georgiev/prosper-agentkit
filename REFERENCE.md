# Prosper Agent Kit: reference

Every piece, setting and file in detail. For how the pieces work together, start with [README.md](README.md).

Guard hooks, safe defaults and named workers for Claude Code, installed and removed by Prosper as one kit. Each part is its own
piece: you can switch any piece off on the install sheet and keep the rest.

## What it changes

- `rules`: adds one import line to your `~/.claude/CLAUDE.md` that loads this kit's `CLAUDE.md`: the whole working
  rule set (modern CLI tools, monitors, the ledger and memory through `todo.py` and `memory.py`, the supervisor and
  worker protocol, PR links, Slack messages through `slack-say.py`), naming the kit's bin folder once as `KIT_BIN=<path>`
  and every tool as `$KIT_BIN/<tool>` after it. It ends by importing your own `local.md` from the kit's config folder. It stays on while any other instruction piece is on. It does not repeat the killguard-rules, prodguard-rules, prosper-rules or workers-rules pieces: turning one of those off drops its rules from every session.
- `killguard-tools`: the `safekill` command in the kit's bin folder. `safekill [-n] [-s SIG] <pattern>` lists your
  processes whose command line matches, one line per pid, then signals them by pid. It signals nothing when the
  pattern is under 6 characters or only digits, or when any match is a Claude Code or dch session or a Claude Code Bash
  tool shell; `-n` only lists.
- `killguard-hook`: a `PreToolUse` hook for `Bash` and `Monitor` that denies `pkill` and `killall` in any command
  position. Needs `killguard-tools`.
- `killguard-rules`: instruction text: kill the pid you recorded, use `safekill` for a pattern. Needs `killguard-hook`.
- `removeguard-tools`: the `saferm` command in the kit's bin folder. `saferm [-n] [-f] [-g] <path>...` deletes
  recursively only below allowed scratch prefixes, and refuses a symlinked path, a guarded folder, a git repo or
  worktree, and more than 5000 entries without `-f`. One refusal deletes nothing.
- `removeguard-hook`: a `PreToolUse` hook for `Bash` and `Monitor` that denies a recursive delete (`rm -r`,
  `find -delete`, `find -exec rm -r`, `xargs rm -r`) whose target is a bare or inherited variable, a command
  substitution, a top-level or guarded folder, a session socket folder, or a git repo or worktree. Ordinary deletes
  pass. Needs `removeguard-tools`.
- `removeguard-rules`: instruction text for safe recursive deletes. Needs `removeguard-hook`.
- `cdguard-hook`: a `PreToolUse` hook for `Bash` that denies a top-level `cd` or `pushd` to any folder but the session's start folder (main session only; subagent calls pass, their `cd` does not persist) (Claude Code carries it into every later call); a `cd` in a subshell, a substitution, a quoted string or a heredoc passes, and so does one it cannot resolve.
- `prodguard-tools`: guarded `gcloud`, `aws`, `kubectl`, `terraform` and `tofu` in the kit's bin folder. Each runs the
  next real binary on your PATH. Reads pass; a command that is not provably read-only and targets production (what
  your `prodguard.conf` lists) is refused with exit 77, and so is one whose target cannot be told. With no
  `prodguard.conf` nothing is production: every command passes and prints one line saying so.
- `prodguard-hook`: a `PreToolUse` hook for `Bash` and `Monitor` that denies the ways around the guarded copies: the
  real binary by its path, a `which -a` or `command -p` lookup, a `PATH` that puts a real binary first, and a tool
  run by name when the session finds the real binary first (the kit's bin folder is at the end of PATH, so with the
  real CLI installed this is the usual case). Each deny names the guarded copy to use instead. Setting the production
  override, or running a cloud CLI on a pseudo-terminal, is denied as a stop. Needs `prodguard-tools`.
- `prodguard-rules`: instruction text: use the guarded copies, never the override, hand a refused production write to
  you. Needs `prodguard-hook`.
- `compactguard-hook`: a `PreCompact` hook that keeps the compaction summary from growing without bound. When the
  previous summary is over 50,000 characters it saves it to a `compact-archive` folder next to the session transcript
  and asks for a new one of at most 35,000 characters that keeps open work in full and points at the archive for
  finished work. Under the budget it prints nothing; it never blocks a compaction. While the session has a
  `standing-rules.md` beside that folder, it asks every time for a summary of at most 25,000 characters that leaves those
  rules out and lists only what changed in them. `compactguard.py --test` checks it. Needs `compactguard-load-hook` and
  `compactguard-load-2-hook`.
- `compactguard-load-hook`, `compactguard-load-2-hook`: two `SessionStart` hooks that run after a compaction only and load
  `standing-rules.md` again, in two parts because Claude Code caps each hook's output; together they hold about 19,000
  characters, and a longer file ends with a line saying how much is not shown. With no such file and a previous
  summary over 50,000 characters, the first asks the session to make it. The hooks only read the
  file, the session writes it, and a subagent's compaction neither reads nor mentions it.
- `compactguard-rules`: instruction text: follow those summary instructions, search the archive before reopening
  finished work, and keep `standing-rules.md` current. Needs `compactguard-hook`.
- `worker-rules-hook`: a `SubagentStart` hook that hands `worker-rules.md` from the kit's config folder
  (`~/.config/prosper-agentkit/worker-rules.md`) to every subagent at start, as added context. Workers run without the
  CLAUDE.md files, so this is the one place for rules all of them share. With no file it sends the kit's
  `rules/lean-code.md` (the `lean-code-rules` text); your file replaces it whole, never merged. An empty or
  whitespace-only file sends nothing, which is how to switch the default off for workers. It sends at most 16 KB, cut
  at a line end, and never blocks a subagent.
- `lean-code-rules`: instruction text from `rules/lean-code.md`, condensed from the ponytail plugin: the smallest change
  that fully solves the task, reuse before new code, no unasked-for abstraction, a check for new logic, and a closing
  line on what was skipped. It is the same file the `worker-rules-hook` sends by default, so main sessions and workers
  get one text without a `local.md` import.
- `prod-change-rules`: instruction text from `rules/prod-change.md` for a medium- or high-risk change that reaches
  production through a merge (no risk label is low risk and needs nothing): a risk call at plan time (a label, `risk:medium` or `risk:high`; migrations, production infrastructure, auth
  and money paths, data a revert cannot undo, cross-team contracts, and no rollback or backup plan are high), a
  `## Rollback` section and the release checklist in the PR, a backup for what a revert cannot undo, and the person
  merges a high-risk PR. `pr-watch.sh` enforces the label, the trigger paths and the rollback heading.
- `ledger-tools`: the `todo.py` and `memory.py` commands in the kit's bin folder. `todo.py` keeps per-project work
  ledgers (entries, status lines, rounds, operator questions) in one SQLite database; every write takes
  `--expect-version` and refuses a stale one with exit 3, and needs a writer name (`--actor` or `LEDGER_ACTOR`).
  `todo.py plan <project>` also writes the heartbeat stamp `heartbeat/<DCH_SESSION>.stamp` in the kit's state folder
  (the time, mtime = last plan; nothing with `--no-stamp`, which `heartbeat-watch.sh` uses, without `DCH_SESSION`, for a name outside `[0-9A-Za-z._-]{1,64}`, or when the
  write fails), which `dch-bridge` reads. After every committed write to the questions table (`ask`, `rule`,
  `import-questions`, the schema migration) it also touches `<database file>.questions.stamp` (created if absent, mtime = last
  question change, failures ignored), so a watcher can wait on question changes only.
  `memory.py` keeps Claude Code memory notes in the same database and rewrites the matching file under
  `~/.claude/projects/<project>/memory/` on every write. The database is `ledger.sqlite3` in the kit's state folder;
  set `LEDGER_DB` (or `KIT_LEDGER_DB`; `LEDGER_DB` wins) to a file path to use another one. Run either with `--help` for the commands.
  `todo.py append <project> <id> '<findings>' --kind review --verdict pass|fail [--tier <model>/<effort>|main] --expect-version <v>`
  records a review gate: `--verdict` is required with `--kind review` and refused with any other kind; `--tier` defaults to the
  entry's latest dispatch note, then the latest claimed `--worker`, else it is an error; the event payload carries `verdict`, `tier`
  and a computed `review_round`. `todo.py set-status ... --pr <url>` (repeatable, `<host>/owner/repo/pull/N`, https scheme, or
  `.../-/merge_requests/N`) records PR URLs in the status event, and PR URLs in `--note` are recorded too; `--worker` is
  recorded in the status event as well.
  `todo.py ask <project> <qid> ... --option <text> [--option <text> ...] [--recommend <text|n>]` ends the question
  body with a fixed block, one line each: `Options:`, then `(1) <text>`, `(2) <text>` in the order given, then
  `Recommendation: <text>` (a bare number `n` is written `(n)` and must name one of the options). At most 8 options;
  each option and the recommendation is 1 to 300 characters on one line, else the call is refused and nothing is
  written. `--recommend` alone writes only the `Recommendation:` line. On an existing question the block is appended
  after the new `--body` text, so the last block in the body is the current one; questions asked without these flags
  are unchanged. `todo.py rule <project> <qid> <text> [--expect-version <v>] [--actor <name>]` records a ruling.
  `ask --session <name>` records the asking session (default `$DCH_SESSION`, else none) in the question's `session`
  column; a re-ask keeps the first. `todo.py questions <project> [--status S] [--session <name>]` lists one session's
  questions. Rows made before the column get the asker from `updated_by` when they have no ruling, else none.
  `todo.py tell <kind> <id>` stores the message on stdin (a voice message, say) once under `(kind, id)`, in a table that
  `plan` and the heartbeat never show. `kind` and `id` are 1 to 32 of `A-Z a-z 0-9 . _ -`, not starting with `-`; the
  text is 1 to 12000 bytes of UTF-8 with LF and tab as its only control characters, kept as it came. It prints one JSON
  line (`stored`, `kind`, `id`, `project`, `session`, `again`; `why` when refused), never the text. Exit 0 stored, 5 this
  kind, id and text are stored already, 4 the id holds another text, 2 kind, id, text or the call refused, 1 anything
  else (a database locked for 4 s included). The session is `DCH_SESSION_HARNESS`, else `DCH_SESSION_ALIAS`, else
  `DCH_SESSION`. The project is the first of those three names that is a project (an alias gives its queue), else the
  longest `paths` claim found in `DCH_SESSION_CWD`, else the longest project name found in one of its folders, else
  none; it never adds a project. `todo.py messages [--project P] [--session S] [--kind K] [--limit 20]` prints them as
  JSON, newest first, text included. dch runs `tell` when its config has `tell_command = <kit bin>/todo.py tell`.
  `todo.py schedule add <project> <name> --cron '<5 fields>' (--prompt <text> | --prompt-file <path>) [--actor <name>]`
  records a recurring session job (unique per project and name; a bad cron, a missing file or a taken name is refused;
  a prompt file's sha256 is stored with it);
  `schedule list <project>` prints them as JSON (with `created_by`, `prompt_sha256` and `prompt_file_matches`, null
  for a text prompt), `schedule remove <project> <name>` deletes one and records a
  `schedule:remove` event, and `schedule ran <project> <name>` stamps `last_run_at` (the job's prompt calls it first).
  `plan` prints one `[SCHEDULE] <name> cron '<cron>' last run <time|never> added by <created_by>` line per job after
  the entries (no prompt; `schedule list` has the full prompts), and `[SCHEDULE STALE] ... | prompt <json text>|prompt-file <path>` once the cron (local time) should have fired twice since the last run,
  15 minutes' grace each, so hours and days a cron never fires in do not count; an unreadable cron is never flagged.
  A prompt file whose hash no longer matches, or that is gone, prints `[SCHEDULE CHANGED] ... | prompt-file <path>
  edited since add|missing` instead (a row made before the hash column counts as edited); remove and re-add it once
  the operator has read the file. A session re-arms only its own schedules (created_by is its name) and ones the
  operator asked for; workers never run `schedule add` or `remove`.
  `todo.py parts import <project> <plan> <file.tsv> [--rows A-B]` keeps a plan split into single functions, so one that
  a brief leaves out is noticed. The file is tab-separated with the header `part`, `function`, `state`, `entry`,
  `evidence` and optionally `source` (the plan row's own words); `-` is an empty cell, `#12` and `12` are the same entry,
  and a part has one entry. A part id is `<row>.<n>`, or any id without white space. The states are `BUILT` (needs
  evidence), `ENTRY` (needs an entry), `OUT` (its evidence is the operator's words) or empty. One bad line refuses the
  whole file and is named. A second import adds and updates, never removes, names the stored parts missing from the
  file, and leaves a part's home alone where the file's state is empty. An import that moves a part out of `BUILT` or
  `OUT` into another state names it in `home_changed`. `--rows` names each plan row in the range that has no part (`3.1`
  and `3a` are parts of row 3); every range given is remembered. `parts unrange <project> <plan> <A-B>` takes back one
  such range and removes no part. `parts set <project> <plan> <part> --state BUILT|ENTRY|OUT [--entry <id>]
  [--evidence <text>] [--operator '<words>']` gives one part its home (`ENTRY` only on an open entry), and `parts list
  <project> [<plan>] [--lost] [--entry <id>]` prints them as JSON, `lost` saying why a part has no home: no state, an
  entry that is DONE, DROPPED or missing, or a plan row with no part. `plan` prints one `[PART LOST] <plan>: N of M
  parts have no home: ...` line per plan with losses (`heartbeat-watch.sh` wakes on the first, keyed by the plan).
  `set-status --status DONE` refuses while the entry holds `ENTRY` parts and names them; `--parts-left '<why>'` closes
  it anyway, is recorded in the status line and the event, and leaves the parts lost, as a DROPPED entry's are.
  A status changes only through `set-status`: `append`, or a `--note` whose text would give another status, is refused.
  `todo.py stats (<project> | --all) [--since 7d|YYYY-MM-DD] [--by project|tier|actor] [--json] [--hud] [--spend <file>]`
  reports velocity over a window, read-only (exit 4 "no ledger at <path>" when the file is missing; nothing is
  created): closes, lead time (create to final DONE) and cycle time (first IN PROGRESS to final DONE), reopens,
  dispatches and rounds per closed entry, review fail rate (per tier and review round), parked dwell, question rate
  and ask-to-ruling time, closes per day and WIP, PRs landed, commits landed (`commits`: distinct `/commit/<sha>` URLs in the final DONE note, a short and a full sha of one commit count once; never estimated; `--hud` shows `N PRs`, `N commits` or `N PRs + M commits`), idle gaps. Bulk closes (one actor, >= 10 DONE within
  15 minutes) are counted (`closed_sweep`) but left out of the headline `lead_h`/`cycle_h`; `lead_h_all`/`cycle_h_all`
  keep them. Structured fields (`--kind review` events, status `prs`/`worker`) win over the free-text estimate
  for the same entry; estimated numbers carry `estimated` counts in `--json` (schema 1) and a `~` in text. `--hud`
  prints one line; `--spend` merges a spend-report entries file (default `$KIT_STATE_DIR/spend/entries.json`
  when present, else `spend: null`).
  `todo.py search <text> [--project P] [--status S] [--since Nd|YYYY-MM-DD] [--limit 20]` finds the entries (title,
  body) and questions (title, body, ruling) that hold every word of `<text>`, case-insensitive, with `%` and `_`
  literal. It prints a JSON array, newest first: `kind` (`entry` or `question`), `project`, `id`, `status`, `title`,
  `updated_at` (a question's ruling time, else when it was asked) and a one-line `snippet` around the first hit. When
  the limit cuts the list, stderr says so with the total. Read-only: exit 4 when the ledger is missing, exit 2 for an
  empty text.
  `todo.py backup <file>` writes a copy of the ledger under a temporary name, checks it (it opens read-only, SQLite's
  `integrity_check` is ok, no fewer entries, events, memories, messages and questions than the ledger had) and only then
  renames it to `<file>`; a failed check exits 1 and leaves `<file>` as it was. The first `plan` of a local day (not
  `plan --no-stamp`) does the same to `backups/ledger-YYYY-MM-DD.sqlite3` beside the ledger and keeps the newest 7 files
  with exactly such a name, and any that holds more entries or events than the new one (one `[BACKUP SHRANK]` line says
  so); nothing else in that folder is deleted, except temporary files of a killed daily backup older than a day. With
  the `ledger_backup_copy` setting the day's file is also copied to that folder, with the same keep-7 rule;
  the folder is never created, and each machine needs its own, since the names are the same. A failure
  prints one `[BACKUP FAILED] <reason>` or `[BACKUP COPY FAILED] <reason>` line, never fails the plan, and the next
  `plan` tries again. To restore, stop the writers and put a backup in the ledger's place, without the old `-wal` and
  `-shm` files.
  Each memory has a scope: `operator` (a ruling for every project), `repo` (its project's folder, the default and
  what every memory written before scopes became) or `session` (one named session's lane, with the writer's
  `DCH_SESSION` in its `session` column). `memory.py write ... --scope operator|repo|session` sets it; without
  `--scope` a new memory is `session` when `DCH_SESSION` is set and `repo` otherwise, and a rewrite keeps the
  memory's scope and session. `memory.py promote <slug> <name> --scope operator|repo|session` changes one memory's
  scope and prints the old and new one. A slug that starts with `-` (Claude Code's folder names do) goes after `--`.
  `memory.py session-dir --session <claude-name> [--dch <dch-name>] --cwd <abs dir>` composes
  `~/.claude/memory-sessions/<claude-name>/` and prints its path: every operator memory of every project, the
  start folder's project memories (the slug is Claude Code's folder name for `--cwd`) and the session's own
  memories (`session` equal to either name), each as a file, plus a `MEMORY.md` index under 17,000 bytes listing
  operator memories, then the session's, then the project's latest-updated first until the cap (no use counts are
  recorded). When two memories share a name, the start folder's project keeps the bare file name and the other
  gets `~<8 hex of sha1(its slug)>`. A file there that no memory backs moves to
  `~/.claude/memory-sessions/.archive/<claude-name>/`. A name with `/`, `..`, a leading `.`, a control character or
  over 100 characters, a relative `--cwd`, or any error prints an empty line (exit 1); it gives up after 4 seconds.
  `memory.py export --session <claude-name> --repo <slug> [--dch <dch-name>]` composes the same folder and prints
  JSON. A `write`, `promote` or `delete` with `DCH_SESSION` set recomposes the folders that session already has.
  dch runs `session-dir` before each Claude launch when its config key `memory_dir_command` is set to
  `memory.py session-dir` (with the kit's bin path), and points Claude's `autoMemoryDirectory` at the printed
  folder; an empty line keeps Claude's default folder. The key is off until you set it.
  Picking a scope: `session` for a lane's working notes (the default in a named session), `repo` for a fact about
  the codebase, `operator` for a standing operator ruling beyond one repo, set only by `promote` after the operator
  confirms it. `memory.py classify <candidates.tsv> [--out <file.md>]` reads candidate rows (tab-separated: match,
  slug, name, type, description) and the memories' bodies from a read-only database connection, marks each
  `yes`, `no` or `unsure` for "an operator ruling beyond its repo" by fixed rules (a ruling word such as operator,
  never, always or without asking in the name or description, and none of the repo's own words: its folder names,
  stack names, or lane-style names with a digit), groups rows from different repos whose name and description
  share most words, and writes a markdown review list. It promotes nothing.
  `memory.py session-sweep [--dry-run]` moves each folder under `~/.claude/memory-sessions/` that no live session
  (`dch --ls-json`: name, alias, harness, memory_dir) and no History record (`dch --history --json`: name,
  agent name) holds, by folder name or its `.layers.json` names, to `.archive/<name>@<UTC time>/`; it never deletes.
  When either dch call fails or prints no JSON list, or the live list is empty or lacks the caller's `DCH_SESSION`, it moves nothing and exits 1. `--dry-run` prints what would move.
  `DCH_BIN` names the dch program (default `dch` on PATH).
- `monitors-tools`: three watchers in the kit's bin folder, made to run in the background and left alone. Each prints
  only state changes, so silence means nothing changed, and each says so when its backend is unreachable or its
  subject does not exist rather than going quiet. See Monitors below.
- `slack-tools`: the `slack-say.py` command in the kit's bin folder. `slack-say.py [--title TEXT] LINE...` prints a
  short Slack message in a fixed style for Claude to send with its Slack tool; it never sends anything itself.
  `data:`, `done:`, `ask:`, `warn:`, `fix:` and `link:` line markers add an emoji, `owner/repo#N` becomes a pull
  request link once `github_url` is set, money and numbers with a unit go in backticks, and it refuses a bare `#N`, a repeated line, more
  than 6 lines or more than 3 markers. `--selftest` checks it.
- `stuckguard-tools`: the `stuckguard` command in the kit's bin folder: runs a build or test command with a hard
  deadline (snapshot, then kill its process group, exit 124) and a quiet detector (exit 75, the command left running).
  See Stuckguard below.
- `stuckguard-hook`: a `PreToolUse` hook for `Bash` that arms `stuckguard --arm` on a build or test command
  (prepended as its own statement), with a `4h` backstop deadline; the quiet detector ends real hangs. Every session,
  subagents included. Needs
  `stuckguard-tools` and `stuckguard-allow`.
  See Stuckguard below.
- `callbudget-hook`: a `PreToolUse` hook for every tool that counts each `worker-*` subagent's tool calls, reminds it
  to hand off from call 60 and denies all but the handoff from call 80. The main session is never counted. See Call
  budget below.
- `waitguard-hook`: a `PreToolUse` hook for `Bash` that refuses a subagent's second wait of a turn when the turn would
  then take more than 240 s and the prompt cache would lapse. The first call of a turn and the main session are never
  refused. See One wait per turn below.
- `mcpbridge-tools`: the `mcpbridge` command in the kit's bin folder, a stdio MCP server that relays to a remote
  streamable-HTTP MCP server and survives network switches. `mcpbridge <url> [--deadline SECONDS]` (default 120)
  holds each call while the server is unreachable (connection errors, DNS, timeouts, HTTP 404, 502, 503 and 504) and
  retries it with a 1, 2, 4, up to 10 s backoff, re-initialising the MCP session from the client's cached
  `initialize` once the server is back. A call still failing at the deadline gets a JSON-RPC error (`-32000`) and the
  next call is served as normal. A `tools/call` that may already have reached the server (read timeout, stream cut
  mid-response, HTTP 502 or 504) is answered with an error and not retried. Auth is MCP OAuth 2.1 (protected-resource
  metadata, dynamic client registration, PKCE S256, the RFC 8707 `resource`): the first 401 opens a browser and holds
  the call up to 300 s, later tokens are refreshed without asking. Tokens live in
  `~/.config/mcpbridge/<origin>.json` (folder 0700, file 0600, atomic writes, a lock file shared by every running
  bridge) and never go to logs, argv or URLs. `mcpbridge --logout <url>` deletes them. Use it as an MCP server entry:
  `"command": "<kit bin>/mcpbridge", "args": ["https://example.com/mcp"]`. If the first login takes longer than
  Claude Code's MCP startup timeout, reconnect with `/mcp` once the browser says it is done, or start Claude Code
  once with `MCP_TIMEOUT=300000`.
- `spend-tools`: two commands in the kit's bin folder for trimming what a session pays at start (see Startup context
  in README.md). `ctxprobe.sh [dir] [claude args...]` runs one `claude -p` with a one-word reply in `dir` (default: a
  fresh empty temp folder, removed after) and prints its input plus cache read plus cache write tokens; extra args
  measure a variant (`--settings '{...}'`, `--disable-slash-commands`, `--strict-mcp-config`). It needs `claude` and `jq`, makes one small real model call, and exits 1 when the reply has
  no usage. `usage-audit.py [days] [--root DIR]` reads the transcripts changed in the last `days` (default 14) under
  `--root`, else `$CLAUDE_CONFIG_DIR/projects`, else `~/.claude/projects`, and prints built-in tool calls, MCP calls
  per server and per project folder, and Skill calls. It reads only and skips lines that are not JSON.
- `autologin-tools`: `autologin` and `autologin-launchagent` in the kit's bin folder. `autologin` keeps AWS SSO and
  Vault OIDC logins alive without a person, only inside the hours `autologin.toml` approves (see Autologin below);
  `autologin-launchagent` writes the LaunchAgent that runs it. Nothing runs until you write the config and load the
  LaunchAgent yourself.
  `spend-report.py [report] START [END]` is the spend review (see Spend review in README.md); its subcommands are
  `expiry`, `byproject`, `tokens`, `ctxsize`, `revive`, `points`, `accounts`, `fit`, `compact`, `supervisor`, `floor`,
  `entries` (worker tokens and $ per ledger entry and tier as JSON, for `todo.py stats`; under the kit runner it writes `$KIT_STATE_DIR/spend/entries.json` unless `--out` names a file or `-`),
  `stats [--group NAME=a,b ...] [--sessions a,b] [--since 7d|T] [--until T] --json [--out FILE]` (the stats modal's one
  source, schema 1 (later keys are additive): `totals` over every session active in the window, `groups` in the order given with members,
  `totals`, `week_points` (the group's points inside each account's current reset week only, not the window), `qa_spend`
  and `qa_share` (members named `*-qa`: their dollars and their 0..1 share of the group's spend), `defects`
  {`count`, `fail_reviews`, `qa_findings`} (window, by the members' ledger projects: each fail review on those projects'
  entries, plus the finding lines of rounds on a `-qa` member's project by any actor but `worker-*` or on any member's
  project by a `-qa` actor, a finding line being one whose first word is n<N> or f<N> in either case (INFO lines and h<N> holds not counted);
  a project two groups reach counts in each, `totals.defects` counts each event once) and `defects_per_100_usd_qa` (null without QA spend), `sessions` by name, `ungrouped`, `ungrouped_totals` (the totals of those sessions), `unattributed` points and `capacity`;
  every `waste` object (totals, groups, sessions, `ungrouped_totals`, `unattributed.waste`) holds counts and list-price
  dollars: `compactions` {`count`, `median_s`, `p90_s`, `usd`: the dollars of the first main call after each compaction
  (the context fell below 60% of a call over 100k), standing for the compaction}, `cache_expiry_rewrites_usd`,
  `workers_over_200k` (workers whose peak context reached 200k) and `workers_over_200k_usd` (the dollars of every worker
  call made at a context of 200k or more), `ack_messages` (peer messages that only thank or agree) and `ack_messages_usd`
  (the dollars of the first main call after each one); `unattributed.waste` covers workers whose main transcript is
  gone; `capacity.capacity_points` is the seat-weighted account-weeks x 100, exact (`account_weeks` is that count rounded, for readers of an int); `capacity.projection` is per account {`label`, `projected_points_at_reset`, `exhausts_at`}: the last reading's
  points over the time since the current reset week began, carried on linearly to the reset, and when that line
  crosses 100 (null if not before the reset; both null without a reset ahead); each account's measured weekly points
  are split over sessions by list-price weight, accounts by label only; the caller passes group membership each
  time; under the kit runner it keeps read transcript facts in `$KIT_STATE_DIR/spend/scan-cache`) and `selftest`, and `spend-report.py` alone prints them. Its modules live in `lib/spend/`. It reads transcripts from
  `$CLAUDE_CONFIG_DIR/projects` (else `~/.claude/projects`), Prosper's ccpool files from `$PROSPER_CCPOOL_DIR` (else
  `~/Library/Application Support/Prosper/agentpool` (`ccpool` before Prosper's rename)) and the ledger as `todo.py` finds it (`LEDGER_DB` wins), opened
  read-only; a missing ledger is reported, never created. `rules/daily-review-prompt.md` is a daily review prompt to
  give a spend session. `seed/REVIEW.md.example` is an optional review template (failure, file:line evidence, nit cap, skip CI) for a repo to copy as REVIEW.md; never loaded or written by the kit.
- `dch-bridge`: the kit's Claude Code to dch integration point, run with `node`. It is Claude Code's status line
  because that is the hook Claude Code calls on every update with the live session. It prints one line: the model's
  display name and effort level (`model.display_name`, `effort.level` from the stdin payload) as dim text, then a coloured
  Nerd Font glyph and a number, no labels, for the open pull requests (U+F407, blue), the open questions (U+F0186, orange)
  and the pending schedules (U+F1DA, indigo); a count of 0 or unknown is left out. Last comes `heartbeat <age>` in red
  (hours, days from 48 h) when the session's heartbeat stamp (`heartbeat/<DCH_SESSION>.stamp`, written by
  `todo.py plan`) is stale: Monday to Friday 08:00-19:00 local only, and 2 h or more since the later of the stamp and
  today's 08:00. No stamp (a session that never ran `plan`) or no `DCH_SESSION` shows nothing. The pull request count is the bridge's
  own `open_total`; the other two come from `dch --xray <DCH_SESSION> --questions --json` and `--schedules --json`,
  counted as Prosper's Questions (open: not done or dropped) and Schedules (pending as drawn) tabs, read by a detached
  refresher into `hud/xray-<session>.json` when that is older than 30 s, so the line never waits on dch. Without
  `DCH_SESSION`, or when dch is missing or fails, those two are left out. Each run pushes the session's pull requests, model and effort to dch (`dch --meta <DCH_SESSION> '{"prs":{"open_total":N,"checked":S,"open":[…],"merged":N},"claude":{"claude_session_id":"…","model":"…","effort":"…","at":S}}'`,
  at most 50 open ones, each `{url,repo,num,title}` plus, when known, `ci` (`pass`/`fail`/`pending`), `review` (`approved`/`changes_requested`/`required`), `threads` (unresolved review threads), `threads_total` (resolved and unresolved), `approvals` (latest reviews that approve), `approvers` (their GitHub logins, at most 20; left out when none is known), `comments` (conversation plus review comments; left out when the PR has more than 100 review threads), `draft`, `mergeable` (`conflict`) and `autoMerge`), at once when they change and again every 30 s, so a push dch missed or cleared is repaired. `checked` is the epoch seconds of the last time `gh` answered for every listed pull request (left out until the first such read); it moves with each poller pass that reads every listed pull request, so it does not make each run push. `claude` is the model id and effort level from the stdin payload (`model.id`, `effort.level`; `effort` is left out when the payload has none), and `at` the epoch seconds when this set became current: it moves only when the session id, model, effort or `DCH_SESSION` changes, not on an unchanged render or restart. The latest set is kept in `hud/claude-<session>.json`, so the poller and the Refresh button push it too; `claude` is left out until a render has named a model.
  The status line never asks `gh` itself. Inside dch, a render of a session with open pull requests only makes sure the
  one PR poller for the machine runs (`dch-bridge/poller.mjs`, started detached; `hud/prs-poller.pid` keeps it single and
  is taken over when its process is gone, it has not been refreshed for a minute, or it names another kit version or
  none: after a kit update the next render of any session starts a new poller, and the old one exits by itself). "The machine" is one kit state
  folder: the lock, the trigger and the lists live under `KIT_STATE_DIR`, which the kit runner sets for every hook,
  render and `$KIT_BIN` tool. A script run straight from the kit's `live/` folder falls back to the XDG data folder
  and gets a poller of its own there, so run the tools through `$KIT_BIN`. The poller keeps no dch child: it runs
  a one-shot `dch --ls-json` before a pass and at most every 30 s while it sleeps (at once after a trigger; a read
  that hangs past 10 s is killed and the previous set stays), and reads only the live sessions' lists (a row's `claude_session_id` is the session, `name`
  its `DCH_SESSION`), so an ended session's list, or the one a session had before `/clear`, is not polled. Each pass
  reads every open pull request of every live session once, deduped by URL, in one batched GraphQL call per host (50
  pull requests per call at most; an error on one pull request leaves the others' answers in place), writes each
  session's own list back and pushes it to that session's dch meta. It reads again after about 15 s while any check run
  is pending or a pull request changed or was added in the last 5 minutes, else after 2.5 minutes; a rate limit (HTTP
  429, a secondary-limit 403, a GraphQL `RATE_LIMITED`) waits for `Retry-After` or the reset time, at least 1 minute,
  doubling per limited pass up to 15 minutes. `prs-add`, `prs-hook` (a push or a `gh pr create`, `merge` or `ready` in
  any session), every state line of `pr-watch.sh` and any caller of `requestPass()` (each stamps
  `hud/prs-poller.trigger`) wake it for a pass at once. Between passes it asks `GET /notifications` through `gh`
  (`If-None-Match` and `If-Modified-Since`, at most once per `X-Poll-Interval`; it never marks anything read): a 304 is
  free, and a notification about a tracked pull request runs a pass at once. A token without the notifications scope,
  or a failing `gh`, turns that check off until the poller exits. It exits after 10 minutes with no live session
  tracking an open pull request, and at once when dch is missing (then renders wait 30 s before starting another);
  SIGTERM, SIGINT and SIGHUP stop its `dch` child and free the lock first. Without
  `DCH_SESSION` the session is outside dch: when its state is older than a minute the render starts a detached read
  of that session alone (one batched call per host). It never waits on dch or `gh`. Without `DCH_SESSION` it pushes
  nothing. Its files (pull request state, the last push, the X-ray counts, the poller's lock and trigger) live in
  `hud/` in the kit's state folder. Once a day the X-ray refresher removes the files of sessions idle for 60 days, except
  those with an open (or unreadable) pull request list, and temporary files a crash left over a day ago. It replaces
  your status line while it is on; Remove puts yours back.
- `prs-hook`: a `PostToolUse` hook for `Bash` that feeds `dch-bridge`. When a `gh pr create` command
  finishes, each pull request URL (https, any host, then owner, repo, `pull` and the number) it printed is added to the
  session's list; anything else adds nothing. Only a call that runs `gh pr create` as a command counts: output printed by
  a script, heredoc or `rg` that merely mentions it adds nothing. A host missing from gh's `hosts.yml` (when it lists
  any) is refused, and the background check drops one already listed, since gh can never read it. A `git push` (not
  `--dry-run`/`-n`) or `gh pr create`, `merge` or `ready` run as a command asks the PR poller for a pass at once and,
  inside dch, starts one when none runs. It never blocks and prints nothing. Needs `dch-bridge`. A session with no kit PR state takes its list once from the pre-kit HUD file (`~/.claude/hud/prs-<session>.json`) and never changes that file.
  It also fires for the calls a subagent makes, under the main session's id, so a PR a worker opens is caught too.
  When a `gh pr create` call shows no pull request URL (`| tail -2` cut it off, or it went to a file), the hook asks
  `gh pr view` in the background for the open pull request of its head branch (`--head`/`-H`, glued `-HX` included,
  else the branch checked out where it ran, each plain `cd <dir> &&` or `;` before it counting, a relative one too) in
  its repo (`-R`/`--repo`, `OWNER/REPO` or `HOST/OWNER/REPO`, else the one gh infers there); an all-digit head is a
  branch, looked up with `gh pr list --head`. Only a real `gh pr create` command counts: a line that only mentions it
  (`echo gh pr create`, a quoted string, a comment) and `--help` do nothing. Heredoc bodies are data, a `cd` inside
  `( )` lasts until its `)`, redirects among the create's flags are skipped, and `-dH X`/`-fwR X` clusters are read;
  only unquoted `( ) ; & | < >` are shell operators. A create gh itself would refuse (an extra argument, a value flag
  with nothing after it) and any other form it does not understand resolve to nothing.
  It cannot see a `gh pr create` run in the background or inside a script under another name; the Refresh button below finds those it can.
- `prs-tools`: `prs-refresh --session <dch session> [--sid <id>] [--transcript <path>]`, the X-ray PRs tab's Refresh
  button in Prosper (the kit's `prs.refresh` command runs it, so the button needs System Access for the kit). In one
  run of at most about 7 s (inside the host's 10 s process cap) it adds the pull requests the session's transcript and
  its subagents' transcripts (`<transcript dir>/<sid>/subagents/*.jsonl`, the newest 100; the last 8 MiB of each) show
  a `gh pr create` printed, asks `gh` about every open one now, and pushes the list to dch at once, so `checked`
  moves. A PR found this way is
  listed once `gh` says it is open; one already merged or closed is never added or counted. Without `--sid` the
  session id is the one last pushed under that dch session; without `--transcript` it is looked up in
  `$CLAUDE_CONFIG_DIR/projects`. A `--transcript` must be an absolute
  `<config>/projects/<project>/<name>.jsonl` path as given (under any Claude config folder; symlinked folders on the
  way are fine), and when it exists, a regular file whose real name ends in `.jsonl`; anything else fails. One not
  written yet (a new session) has nothing to scan, and the open PRs are still asked about and pushed. A `cd ~user`
  before the create is not followed, here or in `prs-add`. A create whose
  output lost its URL is resolved by the same rules as the `prs-add` hook. Needs `dch-bridge`.
- `guard-examples`: copies `removeguard.conf.example`, `prodguard.conf.example`, `autologin.toml.example`,
  `settings-recommended.example.json` and `REVIEW.md.example` into the kit's config folder once. They are examples only: the guards read
  `removeguard.conf` and `prodguard.conf` (and `autologin` reads `autologin.toml`), never the examples, and nothing reads the settings example (see
  Recommended settings below). `REVIEW.md.example` is a review template a person may copy into a repo as REVIEW.md; the kit
  never writes it into a repo.
- `workers`: installs six agent files into `~/.claude/agents/`: `worker-haiku.md` (read-only), `worker-sonnet-low.md`,
  `worker-sonnet-medium.md` and `worker-opus-low.md`, `-medium` and `-high`. Each is the
  general-purpose agent with its model, effort and tools pinned. They run without the CLAUDE.md files and call the
  kit's tools as `$KIT_BIN/<tool>`; the prompt that spawns one names the folder (`KIT_BIN=<path>`). If a file of the same
  name is already there and the kit did not write it, it is left alone and the piece reports it as refused.
- `agents-optional/` (no piece, nothing installs it): `worker-opus-xhigh.md` and `worker-opus-max.md`. They were in
  `workers` until 0.4.16 and went unused for the whole worker trial. To opt in, copy one into `~/.claude/agents/` yourself
  after updating to 0.4.16; from then on the kit never writes or removes a copy you made. An install that had them
  from an earlier version loses them at the next apply, unless you edited one (an edited agent file is kept).
- `workers-rules`: instruction text that tells Claude to hand work to those named workers and how to pick a tier.
  Needs `workers`: switching `workers` off switches this off too.
- `prosper-rules`: instruction text for Prosper's control CLI, `ProsperApp ctl` (the binary inside Prosper.app): run
  `describe` first, then the commands (start, read, talk to or resume agent sessions, X-ray search, layouts, settings).
  It also says how to hand the person a command that needs them (a shell beside the session, closed afterwards), and to
  ask Prosper about programs, memory, disk and network before `ps` and `top`.
  Changing commands need Prosper's Settings switch "Let agents control Prosper" on; reads never do. The kit has no
  skill piece kind, so this is a rules piece; every worker agent file carries a short pointer to it.
- `deny-system`: 27 deny rules for disk tools, privilege tools and recursive deletes of top-level folders.
- `deny-secrets`: 42 deny rules: 41 keep Claude from reading or editing secret files (keys, cloud and tool
  credentials, `.env` files) and one denies the `Artifact` tool.
- `ask-destructive-gh`: asks before `gh repo delete` and `gh release delete`.
- `allow-readonly`: 17 allow rules for reading and read-only tools (`git status`, `git diff`, `git log` and similar).
- `allow-git`: 15 allow rules for local git writes (`git add`, `git commit`, `git switch` and similar) and `gh pr merge`.
- `allow-build`: 7 allow rules for build and test commands (`swift build`, `swift test`, `go test` and similar).
- `stuckguard-allow`: 1 allow rule, the one the `stuckguard-hook` piece needs: `stuckguard --arm` from the kit's bin
  folder (it runs nothing itself). The hook needs this piece, so switching it off switches the hook off too.
- `allow-network`: 4 allow rules for `curl`, `wget`, `ssh` and `kubectl`.

The four guard hooks are marked `on_error = "deny"`: when Prosper's kit runner cannot run one (bad arguments, `kit.env` missing or unsafe, input over 1 MiB, a failing `.pre` hook, a missing script), the tool call is blocked rather than let through. This needs Prosper 2.175.0-beta.50 or later.

If a broken runner state blocks every `Bash` and `Monitor` call (each refusal ends with "blocked: this deny guard fails
closed"), an agent's `Bash` is blocked too, so its only way out is `Edit` of `~/.claude/settings.json` (remove that
hook group). You can run the kit's Repair (Settings, Agent Kits, or `ProsperApp ctl kits.repair` from your own
Terminal), or switch the failing guard piece off there (`ProsperApp ctl kits.apply` with it in `off`).

The guards are a seatbelt, not a boundary: they read the command text, so `eval`, `bash -c "$x"`, a script file or a
delete written in another language get through. The removeguard hook allows a command it fails to parse rather than
block every call. prodguard does not see `bq`, `gsutil`, `helm` or `k9s`, AWS keys whose profile names no account, or a
bucket-only target; your cloud permissions are the boundary. Its override needs a person typing `production` in their
own terminal, outside any agent session.

Permission rules are added to `permissions.allow`, `permissions.deny` and `permissions.ask` in
`~/.claude/settings.json`; rules you already have stay.

### Monitors

Start them as background commands (Claude Code's `Monitor` tool turns each printed line into a notification). They
poll every 5 minutes or less and exit when the subject reaches an end state.

- `pr-watch.sh <pr-number|url> [owner/repo] [local-repo-dir]`: a pull request's state, merge state, review decision,
  unresolved review threads and failing or pending checks, one line per change; each such line also asks `dch-bridge`'s
  PR poller for a pass (it touches `hud/prs-poller.trigger` in the kit's state folder, if there). It reruns jobs that failed without a
  failed step (runner or network trouble), holds while the status page in `actions_status_url` reports an Actions
  outage, and with a local repo folder
  pushes an empty commit as the last retrigger (never on an approved pull request: the new head would dismiss the
  approvals, so it exits 3 asking for a rerun by hand). It merges the pull request once it is approved, green with at least one reported check and has no
  requested reviewer (`AUTOMERGE=0` only watches; `MERGE_METHOD=merge|rebase|squash`, default `squash`). It exits 0
  when the pull request is merged or closed, and 3 when only the author can move it, with the next action on the last
  line (an exit over threads first lists every unresolved thread: id, `path:line`, opener, first line): new review
  comments on an unresolved thread, unresolved threads already open when the watch starts, a draft,
  a merge conflict, CI red with a failed step or after its reruns are spent (a red whose every failed run has a newer
  attempt queued or running is pending: it logs `rerun pending` once and the rerun's result decides; a cancelled
  rerun is red, and an unreadable lookup keeps the last verdict), changes requested, an approved green
  head still BLOCKED (a missed thread). With `ai_reviewer` set it also exits 3 when the bot reviewed clean without
  approving (over its auto-approve size), refused the pull request as too large (`ai_bounce_marker`), or left a
  CHANGES_REQUESTED on an older head. A pending check waiting on a CODEOWNERS team is named once and watched on. A
  newer watch of the same pull request stops the older one. Before it merges it reads the labels, body and changed
  files once: a `risk:high` label, or a changed file under a `migration` or `migrations`, `migrate`, `prod` or `production` folder
  (Flyway's `db/migration` included), is never merged or armed: it logs one line starting `ask the operator:`
  with the `prod-change-rules` checklist, turns merging off and keeps watching, so the person's merge or close ends
  the watch with 0 and `--audit` sees a live watcher. A `risk:medium` label needs a `## Rollback` heading (up to three
  leading spaces) in the body (exit 3 without it) and logs a reminder to watch the rollout. A pull request with
  neither is merged as before, with no extra line. Only the first 100 changed files are read. The settle window
  (`PR_WATCH_SETTLE`, default 60 s) counts from the head's latest check suite (a sha pushed elsewhere earlier carries old suites; the pull
  request's own must register too), or from the watch's first sight of the head while it has none, so a restarted
  watch does not wait again. MERGED or CLOSED ends the watch with 0 before any other exit, comments that land with
  the merge included. After an `unreadable for Nm` line, the first good read logs `readable again after Nm
  unreadable:` with the state. `-h`/`--help` prints the usage and exits 0; an unknown option or a PR that is neither
  a number nor a PR url exits 64 with the usage on stderr, before any `gh` call.
- `pr-watch.sh --detach <pr-number|url> [owner/repo] [local-repo-dir]`: the same watch started in its own session
  (nohup, setsid, stdin from `/dev/null`), so it outlives the shell, the Monitor and the session that started it. It
  appends to `$KIT_STATE_DIR/pr-watch/<owner>/<repo>/<n>.log` (folder 0700; without `KIT_STATE_DIR`,
  `${XDG_DATA_HOME:-~/.local/share}/prosper-agentkit`), prints the pid and the log path, and exits 0. Each run starts a fresh log (the previous run's moves to `<n>.log.1`), so a
  follower never shows an old run's end lines. The log's first line, `detached watch of <owner/repo>#<n> starting by
  <session>`, names the session that detached it (`DCH_SESSION`, when it matches `[0-9A-Za-z._-]{1,64}`; without one
  the line ends at `starting`), so that session's `heartbeat-watch.sh` follows it. The current owner is kept in
  `<n>.log.owner` (written whole, then moved into place; a re-detach moves it with the log to `<n>.log.1.owner`). A PR
  that already has a live watcher gets none; its log path is printed. A watcher that is ending, or is not the log's own
  watch, counts only when it is still there 2 seconds later. When that watcher is the log's detached watch and
  `DCH_SESSION` (valid) is not its owner, it is re-claimed only when the owner can no longer be woken by it: the owner
  has no live `heartbeat-watch.sh` (no `heartbeat-watch/<owner>.<project>.pid` whose pid is alive and runs
  `heartbeat-watch.sh <project>`), and the new name is the owner renamed by a restart (dch adds or bumps a trailing
  `-<k>`, k 2 or more: one name is the other with one such suffix removed, or both are equal with one removed each; a
  `-1` is part of the name). A live detached watch with no owner (no `<n>.log.owner` and no `by <session>`: detached
  by kit 0.4.34 or older, or with no valid `DCH_SESSION`) is claimed by any session with a valid `DCH_SESSION`.
  Then `<n>.log.owner` names the new session and the log gets a `detached watch of <owner/repo>#<n>: owner now
  <session>` line, so re-running `--detach` on every open PR after a restart hands the live watches to the new
  session's heartbeat; no second watch starts. Every session pushes as the same GitHub user, so `--audit` lists other
  sessions' PRs too; their watches stay with them (`owned by <session>; left with it`). The rename match also pairs
  distinct sessions such as `perf-2` and `perf-3`; the live-heartbeat check guards that case. An ownerless watch that a
  session still follows with `--follow` gets a second notifier once claimed: its end wakes both (a duplicate wake, not
  a missed one). The same owner, or no valid `DCH_SESSION`, changes nothing. The log's last line says how the watch ended
  (`exit 0 (MERGED)`, `(CLOSED)`, or `(stopped by SIGTERM, not merged)`). A `kill` ends a watch that sleeps between two
  polls at once, and one that is reading GitHub when that read returns. A plain
  `pr-watch.sh <n> <owner/repo>` run while that detached watch is live neither stops it nor watches: it logs
  `detached watcher live (pid N), following its log: <log>` and becomes `tail -n +1 -F <log>`. This is how to
  arm it; the session's `heartbeat-watch.sh` wakes it when the watch ends, or, with no heartbeat running, follow it
  with `--follow` below. The merge never depends on the follower.
- The shared watcher (`pr-watch.sh --waiting`, started by the watches, never by hand): one process per machine for every
  detached watch whose pull request only waits on a person. A detached watch hands its pull request over when it will not
  merge it (merging is off: high risk, `AUTOMERGE=0`, a rejected merge; or a requested reviewer holds it), or when it
  reports it stuck on a reviewer or a CODEOWNERS approval. It does not while a job is pending, a merge was requested,
  the merge state stays `UNKNOWN` (it is read again for up to 20 s, since GitHub computes it on the first read after a
  push to the base branch) or is not the one it decided on, a read failed, or its environment sets a GitHub login (`GH_TOKEN`, `GITHUB_TOKEN`,
  `GH_ENTERPRISE_TOKEN`, `GITHUB_ENTERPRISE_TOKEN`, `GH_CONFIG_DIR`, or an `XDG_CONFIG_HOME` other than gh's
  default `$HOME/.config`): the shared process uses only gh's stored login, so on a machine that has nothing but a token
  in the environment every watch keeps its pull request. A hand over that is put off is tried again on every poll while
  the pull request reads the same, with no second `STUCK` line before its time, and the log says why, once while the
  reason stays the same: `not handed over to the shared watcher: <reason>`. It writes `pr-watch/<owner>/<repo>/<n>.waiting` (its settings
  and a baseline that equals what it decided on, else it polls again), logs `handed over to the shared watcher (pid N)` and
  ends with no end line. Every 5 minutes the shared process reads all records in one GraphQL call per host (50 pull
  requests a call): state, draft, head, merge state, review decision, unresolved threads without the held ones, newest
  comment, latest review, the check rollup (its state and the number of checks in each state), requested reviewers and
  labels. Merged or closed: it writes the state line and the usual end line to the log. Any other change: it starts the
  ordinary detached watch again on the same log with the recorded settings and the log's owner (`back from the shared
  watcher (changed: <fields>): detached watch started (pid N)`), and that watch decides, so nothing here merges, reruns
  or exits 3. Merging that was off stays off, also when the `risk:high` label is gone: `--detach` on a
  waiting pull request starts nothing and leaves that setting, so merging comes back only with a `--detach` after the
  watch that came back has ended (exit 3, or stopped); until then a person merges. A failed query, a pull request
  missing from the answer and `UNKNOWN` are no change; the `unreadable` and `readable again` lines follow the same rule as
  above. While the process is live, `--audit`, `--detach` (its re-claim rules included), `--follow` and a plain run treat
  a waiting pull request as watched. `pr-watch/waiting.lock` holds its pid, start time and kit version: a dead,
  reused or other-version lock is taken over, and a process that lost the lock leaves by itself. It ends after 10 minutes
  with no record. Its own output is `pr-watch/waiting.log`.
  `PR_WATCH_WAITING_INTERVAL` (seconds, default 300) sets its interval.
  A closed session's pull request: before it writes the end line or hands the pull request back, it checks the log's
  owner. When that session has no live `heartbeat-watch.sh` and `dch -lj` lists it neither by its name (a long one as dch
  shortens it) nor by one a restart gave it (a trailing `-<k>` added, bumped or removed), the owner becomes the session of
  the first live `heartbeat-watch.sh` that audits the repository's owner, in pid-file name order (one with no
  `DCH_SESSION` is passed over), the log gets `owner now <new> (<old> is closed)`, and that session's heartbeat wakes on
  what follows. So a session between two heartbeats, paused for the night or restarted keeps its pull requests. With no
  such heartbeat, or no owner at all, nothing changes and `--audit` lists the pull request as before. dch (`DCH_BIN`,
  default `dch`) is asked at most once a pass, only for a pull request that ends or comes back and whose owner has no
  live heartbeat, for at most `PR_WATCH_DCH_TIMEOUT` (default 5) seconds; no clear answer counts as an open session.
- `pr-watch.sh --waiting-ensure`: starts the shared watcher when a pull request waits and none of this kit's version is
  live (after a crash, a reboot or a kit update); prints one line then, and nothing when there is nothing to do. Exits 1
  when it could not start. Every `--detach`, hand over and `heartbeat-watch.sh` sweep does the same.
- `pr-watch.sh --follow <log>` or `--follow <pr-number|url> [owner/repo]`: prints the detached watch's log (one
  `… N earlier lines not shown; full log: <log>` line and the last 150 when it is longer; `PR_WATCH_FOLLOW_TAIL`
  sets 150) and each new line (read every `PR_WATCH_FOLLOW_INTERVAL`, default 10 s), blocks until its end line, then exits
  with the watch's code (0 merged or closed, 3 the author owes the line above). Run it as one background Bash: one
  notification, no 30-minute cap. A watch gone without an end line exits 1. A Monitor on `tail -n +1 -F <log>` stays
  the option for every line live. It is for a single PR outside a heartbeat: a session running `heartbeat-watch.sh`
  needs no `--follow` per PR. It reads logs with or without the `by <session>` owner.
- `pr-watch.sh --threads <pr-number|url> [owner/repo]`: every unresolved review thread once, headed by the count,
  one line each with its id, `path:line`, opener and first line (held threads marked). Exits 1 when the query
  failed.
- `pr-watch.sh --audit [owner]`: one line per open pull request you authored (under `owner`, or everywhere) that is a
  draft, has changes requested or unresolved threads, is in conflict or red, or has no live watcher (no running
  `pr-watch.sh <n> <owner/repo>` or `pr-watch.sh <url>`, and no live `--external` registration; a PR under a live
  `--hold` reads `held on <project> <question id>` instead), with every reason; a CLEAN, green PR owing nothing else reads
  `green, unmerged, no live watcher` (nothing would merge it); a red being rerun reads `rerun pending`, not owed on
  its own (the watcher still is); the last line is the count,
  `audit: <owed> of <total> open PR(s) owe an action, <h> held`. Exits 0 when nothing is owed, 3 otherwise, 1 when
  the query failed. It kills nothing.
- `pr-watch.sh --external <pr-number|url> [owner/repo] --pid <pid>`: registers a watch-only watcher of the PR held by
  the session in `DCH_SESSION`, for a PR it watches by other means (its own script, say, on a repo where it does not
  run `pr-watch.sh`). It writes `pr-watch/<owner>/<repo>/<n>.external` (next to the `--detach` log; written whole,
  then moved) with the session, the pid and that pid's start time (`ps -o lstart=`). `--audit` counts it as a live
  watcher while that pid is alive with the same start time, so a dead or reused pid is ignored and needs no cleanup.
  It merges nothing. Exits 64 without a valid `DCH_SESSION` or a live pid.
- `pr-watch.sh --hold <pr-number|url> [owner/repo] --oq <project> <question id>`: marks a PR that waits on an
  operator question in the ledger (an approved PR red only for something the operator must supply, where an armed
  watch would exit 3 at once). It writes `pr-watch/<owner>/<repo>/<n>.hold` (written whole, then moved) with the
  session in `DCH_SESSION`, the project and the question id. While `todo.py questions <project> --status OPEN` lists
  that question, `--audit` reads the PR as `held on <project> <question id>` instead of `no live watcher`. A held PR still prints its line,
  but it counts as owed only for the author's own actions (a draft, changes requested, unresolved threads, a
  conflict), never for red or the missing watcher, so a PR red only on the operator's answer owes nothing. Once the
  question is ruled, dropped or gone, or the ledger cannot be read, the hold is void and the PR reads as unwatched
  again, so its owner re-arms a watch: a hold never outlives its reason. A live watcher outranks a hold, and arming a watch on the PR (`--detach`, a plain run, `--external`) removes its `.hold`. It merges
  nothing. Exits 64 without a valid `DCH_SESSION`, project or id, and 1 (nothing written) unless the question is
  OPEN now. A hold by another session is replaced: the last one wins, and the output names the hold it replaced.
- `gh-run-watch.sh <run-id> [owner/repo]` or `gh-run-watch.sh --sha <sha> --workflow <name> [owner/repo]`: one
  GitHub Actions run to its end, with each job's result and the failed step names. The `--sha` form waits for the
  run to be created. Without `owner/repo` it uses the current folder's repo, and it refuses to start (exit 2) when
  there is none, or when the commit or run does not exist. Exits 0 on success, 1 on any other result.
- `k8s-deploy-watch.sh <kube-context> <namespace> <deployment>`: a Deployment's ready count, image and pods (name,
  12 characters of the image digest and the `pod-template-hash` label). It refuses to start (exit 2) when the Deployment does not exist, stays quiet
  while the cluster is unreachable and says when it is back, and reports a Deployment deleted mid-watch.
  `K8S_DEPLOY_WATCH_INTERVAL` sets the poll interval in seconds (default 300). It exits 0 with one `settled:` line
  once the rollout has settled: the controller has observed the current spec (observedGeneration is at least the
  generation, so a status left from the previous rollout never counts), ready, updated and desired replicas are equal
  and every pod runs one imageID, none pending, on one `pod-template-hash`. A pod's imageID is that of the container
  named like the spec's first container, so an injected sidecar listed first cannot hide old app pods. A Deployment
  scaled to zero settles once observed with no pods left. A pod with no `pod-template-hash` label, such as a debug pod
  the selector matches, is listed but left out of the settle and arm checks, its imageID too. So is a Failed or
  Succeeded pod, listed with a `!Failed` or `!Succeeded` marker: an evicted pod of an old ReplicaSet keeps its hash
  until pod GC, and would otherwise hold the settle back or pass for a rollout at arm. Exit 0 needs a rollout
  seen: the settled hash is not the one hash every pod carried at arm time (the first pods read that succeeded, so an
  unreachable cluster or a failed read at arm only defers it). A resize or a pod restart keeps the hash, so neither
  counts; a template change, `kubectl rollout restart` included, mints a new one. Any read with two or more hashes (a
  rollout in progress, at arm or later) is a rollout seen: the next settle on any one hash exits 0, a rollback to the
  old one included. Scaled to zero counts when pods ran at arm. Otherwise,
  as for a watch armed before the apply that reads the previous rollout, it exits 5
  with one `already settled at arm:` line (the image, the hash and the pods at arm; if that is the new image the
  deploy is done, otherwise re-arm after the apply). `K8S_DEPLOY_WATCH_UNTIL` is its deadline in seconds of
  polling (default 14400, 4 h; 0 turns it off), outages included: there it exits 4 with one `deadline:` line naming the
  deadline and how to re-arm. Exits 64 on a usage error.
- `heartbeat-watch.sh <project> [owner]`: the heartbeat's wake-on-change, a shell loop with no model. Run it as a
  background command: its exit re-invokes the session. Every `HEARTBEAT_WATCH_INTERVAL` (default 300 s) it runs
  `todo.py plan <project> --no-stamp`, and at most every `HEARTBEAT_WATCH_AUDIT_EVERY` (default `15m`) `pr-watch.sh
  --audit [owner]`, and keeps only the actionable flags: entry id with `[IDLE]` or `[UNBLOCKED]`, entry id with
  `OPEN` when the entry waits on nothing (new work, a re-opened or un-parked entry), schedule name with
  `[SCHEDULE STALE]` or `[SCHEDULE CHANGED]`, pull request URL with each audit reason. Ages, times and thread counts
  are not part of it, so an aging flag is no change, and neither is a flag that was there when it was armed. Every
  session pushes as the same GitHub user, so with a valid `DCH_SESSION` the audit lines are filtered before that, by
  the PR's owner: the session of its live `--external` registration, else the session of its `--hold` (void or not,
  so the holder is the one woken when it goes void), else the owner of its `pr-watch` log
  (`<n>.log.owner` or the start line, even after that watch ended). An owner with no live `heartbeat-watch.sh` that
  audits the PR's GitHub owner (none, or that one, as its `[owner]`) counts as none. This session's PR is kept, another
  session's dropped (its own heartbeat wakes on it), and an unowned one kept only by its holder: the first live
  `heartbeat-watch.sh` of any session that audits that owner, in pid-file name order (C locale; none found keeps it).
  A re-arm keeps its pid file's name, so the holder stays put while watchers re-arm. The filter picks only which flags
  absent at arm wake the watcher: the arm baseline holds every flag unfiltered, so one that was there at arm is no
  change, whoever holds it. Ownership is decided afresh on each audit sweep, so a new flag whose owner or holder goes
  away mid-run wakes the next holder. A new flag wakes its owner or holder, and usually one more watcher in that one's
  re-arm gap; each watcher at most once, so never in a loop. Without a valid `DCH_SESSION` nothing is filtered. It exits
  0 printing the lines that carry a new flag, each line once (a head line, the plan or audit lines, then `act on them,
  sweep, then re-arm`), or 0 after `HEARTBEAT_WATCH_UNTIL` (default `4h`; durations take `s`, `m` or `h`) of
  in-window time with one `deadline:` line that counts the failed sweeps. It runs in business hours only: outside
  `HEARTBEAT_WATCH_DAYS` (default `1-5`, Monday to Friday) and `HEARTBEAT_WATCH_HOURS` (default `8-19`, local, the
  end hour not included; the status line's window) it pauses with no sweep, no exit and the deadline stopped, and
  sweeps when the window opens, so a flag raised overnight wakes the session in the morning. A failed plan or audit (database locked, `gh` down) is not a change: it stays quiet,
  and an audit that failed at arm time takes the first one that works as its baseline. It never stamps the
  heartbeat, so the status line still goes red when the model has not run. A first plan that fails refuses to arm
  (exit 2, with the error). One watcher per session (`DCH_SESSION`) and project, recorded in
  `heartbeat-watch/<session>.<project>.pid` in the kit's state folder: a second start prints `already watched (pid
  N); following it`, waits for that watcher to end and prints its result with its exit code (exit 1 when it ended
  with none), so re-arming never stacks watchers. Arming holds a lock (`<session>.<project>.lock`, a folder; one
  older than 5 s is a crashed arm's and is broken) around the live-pid check and the pid-file write, so two starts at
  the same instant leave one watcher and one follower. A TERM, INT or HUP writes the result at once (the sleep runs
  in the background and is stopped with it). `heartbeat-watch.sh --check <project>` (either order) exits 0 when one is live,
  1 when none is. It finds `todo.py` and `pr-watch.sh` in `KIT_BIN`, else next to itself in the kit.
  It is also the session's one notifier for its own detached PR watches, so a session keeps no `pr-watch.sh
  --follow` shell per PR. With `DCH_SESSION` set, each sweep also reads the `pr-watch/<owner>/<repo>/<n>.log` logs
  this session owns: `<n>.log.owner` names it, or, with no owner file (a log from before them), the first line ends
  `starting by <session>`. At arm it reads each log's first line and owner once, later only those of a log or owner
  file changed since the previous sweep, and a followed log only from where it last read (whole lines);
  `<n>.log.1` is never read. It exits 0 when a followed log gets its end line, printing that log's last
  `PR_WATCH_FOLLOW_TAIL` (default 150) lines and `exit N`, each line prefixed `<owner/repo>#<n>: `, or when a
  followed watch's pid is gone (or is no longer a `pr-watch.sh`) with no end line: `<owner/repo>#<n>: watch gone,
  re-arm`. A watch handed over to the shared watcher is not gone: while the pull request's `<n>.waiting` exists the log is
  followed on (at arm time too, from where it ends), and after a hand back the pid is the last one the log names. Each
  sweep, before it reads the logs, runs `pr-watch.sh --waiting-ensure`, so a shared watcher that died is back within one
  interval. A failure of that (an older or missing `pr-watch.sh` included) stops no sweep and wakes nobody by itself;
  the third sweep in a row that fails while a pull request of this session waits exits 0 once with `the shared PR watcher
  did not start in 3 sweeps, so nothing watches these PRs of <session>` and their list, to be watched again with
  `pr-watch.sh --detach`. The count is kept in `heartbeat-watch/<session>.unwatched`, over re-arms, until a start works.
  Only the session's oldest live watcher (by the age of its `heartbeat-watch/<session>.<project>.pid`, which
  has 1 s resolution; a tie goes to the lower pid) follows the logs, so a session watching two projects is woken once
  per end. Every sweep checks this again: of two watchers armed in the same second that both took the logs (neither
  saw the other's pid file yet), the loser stops following on its next sweep; when the follower exits, the next one
  takes the logs over on its next sweep, as an arm would; and a follower that finds `<session>.exited` written since
  its previous sweep (the other one reported an end and exited) takes the logs over afresh, so that end is not
  reported twice; a log it still followed that the record does not name (picked up after the other one's last scan)
  stays news, so an end there is still reported once. A log that had ended, or whose
  watch was gone, when a watcher took the logs is not new, unless that happened after the session's previous log
  follower finished: on finishing, it writes the logs it still followed (it looks once more for one that became this
  session's since the last sweep, such as a closed session's) to `heartbeat-watch/<session>.exited`, then
  `# <log>` for each log it reported (an arm baseline gets no line; its mtime is the finish time), and the next follower reports, on its first sweep, an ended or gone log listed there or
  written after it, or in the same second and not reported (a merge in the gap between two watchers, which `--audit` no longer lists, still wakes the
  session). A watch detached after arming, or a re-detach of a PR (a new first line), or a live watch claimed by this
  session's `--detach` (re-claimed after a restart, or one with no owner), is followed from its first line on the next
  sweep (a claimed watch was live, so its earlier lines hold no end line); a watch re-claimed by another session is no
  longer followed. Like the other checks it
  runs only in the window: a watch that ends at night is reported at the first morning sweep.
  Upgrade note (0.4.36): the gap record moved from `heartbeat-watch/<session>.<project>.exited` to
  `heartbeat-watch/<session>.exited`, so a watch that ended during the upgrade from 0.4.35 to 0.4.36 is treated as
  baseline once (no wake); `pr-watch.sh --audit` still lists a PR from it that owes an action.
  Upgrade note (after 0.4.41): a record written by 0.4.41 or older has no `# <log>` lines, so a follower that re-takes from
  one may report an end the exited follower already reported a second time, once.

## Requirements

- Prosper 2.175.0 or later.
- Claude Code.
- `sh`, `bash`, `python3` and `awk` on PATH. The hooks use `jq` when it is on PATH and `python3` otherwise. Every kit
  script starts Python through `lib/python3`: `/usr/bin/python3 -I` when the Command Line Tools or Xcode back it
  (without them it is a stub that opens an install prompt), else `python3 -I` on PATH. A pyenv, asdf or conda shim
  on PATH adds about 0.3 s to every start, so the hooks skip it when they can.
- For `dch-bridge`: `node` on PATH.
- For `autologin`: `node`, an installed `playwright-core` folder (named in the config), Google Chrome, and the
  `aws` and `vault` CLIs of its targets.
- For the monitors: `gh` signed in, `jq` and `curl` (`pr-watch.sh`, `gh-run-watch.sh`) and `kubectl`
  (`k8s-deploy-watch.sh`).

## Customise

- Put your own instructions in `local.md` in the kit's config folder (`~/.config/prosper-agentkit/local.md`). Where its
  lines differ from the kit's, they win, and the kit never overwrites it.
- Rules every worker should get go in `worker-rules.md` in the same folder; the `worker-rules-hook` piece hands them
  to each subagent at start (workers do not read `local.md`). Without the file workers get the kit's lean-code rules;
  your file replaces them whole, and an empty file sends nothing. For main sessions, switch `lean-code-rules` off.
- To move a worker to a newer model, edit the `model:` line of its agent file in `~/.claude/agents/`. The file is then
  yours: Prosper keeps an edited file and reports it instead of replacing it.
- removeguard: copy `removeguard.conf.example` to `removeguard.conf` in the kit's config folder
  (`~/.config/prosper-agentkit/`) and edit it. `[allow]` lists the prefixes `saferm` may delete below and replaces the
  default (Claude Code session scratchpads); `[guard]` adds folders the hook and `saferm` refuse. Your home folder,
  `~/.claude` and the system temp folders are always guarded. Outside the kit the tools read
  `~/.config/removeguard/config` instead, and so do they under the kit when `removeguard.conf` is missing.
- prodguard: copy `prodguard.conf.example` to `prodguard.conf` in the kit's config folder and list your production
  GCP projects and project numbers, cluster endpoints, AWS profiles and account ids, and terraform workspaces, one per
  line. A `*` in an entry stands for any run of letters, digits and `-`, so `*-production` covers every name ending in
  `-production`. If you run your own guarded shims, list their absolute folders under `[trusted-shim-dirs]`: a cloud
  CLI found there first on PATH counts as guarded, so the hook allows it by name. Outside the kit prodguard reads
  `~/.config/prodguard/prodguard.conf`.
- Kit settings on the install sheet: `ai_reviewer` is the login of a review bot that re-reviews only on a push or a
  comment starting with `/ai-review`, so `pr-watch.sh` names that comment instead of a re-review request. A value
  that starts with `^` or ends with `$` is a regex, since REST logins carry `[bot]` and GraphQL drops it (an org sets
  e.g. `^<app>(-[0-9]+)?(\[bot\])?$`); any other value is one exact login. `ai_bounce_marker` (default
  `ai-review:too-large`) is the text on the first line of that bot's review when it refuses a pull request as too large. `actions_status_url` is
  the GitHub status page's `components.json` API address; with it `pr-watch.sh` holds retriggers during an Actions
  outage. `github_url` is the GitHub web address `slack-say.py` links pull requests to, and `github_owner` lets it
  link `repo#N` without an owner; `jira_url` and `jira_projects` (comma-separated keys) turn those Jira
  keys into links; `slack_header` is the message's first line.
  `spend_small_accounts` (comma-separated) names the accounts on a smaller plan: `label=weight` (the account's fraction
  of a full-size week, 0 to 1, e.g. `*Team=0.154`) counts its points at that weight in the full-size totals of
  `spend-report.py points`, `accounts` and `stats`; a bare label leaves the account out of them. `ledger_db` is the ledger file
  `todo.py`, `memory.py` and the Ledger Stats view use (it reaches them as `KIT_LEDGER_DB`; `LEDGER_DB` in a shell
  still wins). `ledger_backup_copy` is a second folder, meant to be on another disk, for a copy of each daily ledger
  backup (`KIT_LEDGER_BACKUP_COPY`). All are empty or a plain default until you set them.
- Switch off any piece you do not want on the install sheet; a piece that needs it goes off with it.
- Run your own script before or after any hook or tool: put an executable file named `<name>.pre` or `<name>.post` in
  `~/.config/prosper-agentkit/hooks/`. `<name>` is the piece id for a hook or the status line (`killguard-hook`,
  `removeguard-hook`, `cdguard-hook`, `prodguard-hook`, `stuckguard-hook`, `callbudget-hook`, `waitguard-hook`, `compactguard-hook`, `compactguard-load-hook`, `compactguard-load-2-hook`, `worker-rules-hook`, `prs-hook`, `dch-bridge`) and the command name for a tool (`safekill`,
  `saferm`, `gcloud`, `aws`, `kubectl`, `terraform`, `tofu`, `todo.py`, `memory.py`, `pr-watch.sh`, `gh-run-watch.sh`, `k8s-deploy-watch.sh`, `heartbeat-watch.sh`, `slack-say.py`, `ctxprobe.sh`, `usage-audit.py`, `spend-report.py`, `stuckguard`, `autologin`,
  `autologin-launchagent`). A `.pre`
  that exits non-zero stops the run (exit 2 blocks the tool call for a hook); a `.post` sees
  `KIT_STATUS` and cannot change the output. Prosper runs only a regular file you own that is not group- or
  world-writable.

### Autologin

`autologin` (the `autologin-tools` piece) keeps CLI logins alive so agents and scripts do not stop on an expired
session: AWS SSO sessions and Vault OIDC tokens. It runs only inside the hours you approve and refuses to run when
the config has no `[hours]` section, so there is no always-on mode.

Config: `autologin.toml` in the kit's config folder (`~/.config/prosper-agentkit/`; `--config <file>` for another).
Copy `autologin.toml.example` from the same folder. Every email, address, session and profile lives only in your copy:

```toml
email = "you@example.com"            # the account to pick in Google's account chooser
chrome_profile = "~/.local/share/prosper-agentkit/autologin/chrome-profile"
# setup_url = "<the sign-in page autologin --setup opens: your identity provider's account chooser>"
playwright_core = "~/tools/autologin-deps/node_modules/playwright-core"
# backoff_minutes = 30   aws_bin = "~/bin/aws"   vault_bin = "vault"   state_dir = "..."

[hours]
time_zone = "Europe/Helsinki"           # an IANA zone: daylight saving moves the window with the local clock
days = ["Mon", "Tue", "Wed", "Thu", "Fri"]
start = "08:00"                      # inclusive
end = "20:00"                        # exclusive

[[targets]]
name = "aws"
kind = "aws-sso"
sso_session = "example"              # an [sso-session] in ~/.aws/config
probe_profile = "staging-readonly"   # any profile of that session

[[targets]]
name = "vault-staging"
kind = "vault-oidc"
address = "https://example.com:8200"
# role = "developer"   mount = "oidc"   renew_below_minutes = 60   config_path = "~/.vault-staging.hcl"
```

The file is a TOML subset: strings, whole numbers, booleans, one-line string arrays, `[hours]` and `[[targets]]`.
Anything else is refused with its line number.

Each run (a tick) walks the targets in file order, one at a time (Vault's OIDC callback port 8250 and the Chrome
profile are shared, so nothing runs in parallel):

- `aws-sso`: `aws sts get-caller-identity --profile <probe_profile>` with an empty role-credential cache (a probe home
  that links your `~/.aws/config` and `~/.aws/sso`), so the call has to go through the SSO token. When the token is
  dead it runs `aws sso login --sso-session <sso_session> --no-browser`. Both run through the prodguard copy:
  `$KIT_BIN/aws`, else `tools/prodguard/aws` in the kit, unless `aws_bin` names another.
- `vault-oidc`: `vault status` (no token needed) and `vault token lookup` with `VAULT_ADDR=<address>`. A token whose
  ttl is under `renew_below_minutes` (default 60) is renewed with `vault token renew`; a dead one gets
  `vault login -method=oidc -no-print [-path=<mount>] skip_browser=true [role=<role>]`. A 403 from the gateway in
  front of Vault (VPN off), or any connection error, counts as the network: no login, the next tick probes again.
  Only Vault's own "permission denied" on the lookup, after `vault status` got through, counts as a dead token.
  `config_path` sets `VAULT_CONFIG_PATH` for that target; with Vault's default token helper every target shares
  `~/.vault-token`, so several Vault addresses need a token helper that keys tokens by address.
- The login URL the CLI prints goes to the browser step: a headless Chrome on `chrome_profile`, driven through the
  `playwright-core` folder you name (the kit installs no packages; `npm install playwright-core` in a folder of your
  choice). It clicks only the configured account in Google's account chooser and a consent button (Allow, Allow
  access, Confirm and continue, Continue). It never types: when Google asks for a password or "Verify it's you", it
  sends a notification, pauses every login for the backoff, and stops the tick. Google's transient error page is
  tried up to 3 times, 30 s apart. After a failed login that target waits `backoff_minutes` (default 30).
- No token is printed, logged or written by autologin: CLI output is parsed and dropped, `vault login` runs with
  `-no-print`, and every logged line is scrubbed of Vault tokens, AWS keys and JWTs. The CLIs store their own
  tokens where they always do.

Commands:

- `autologin`: one tick (what the LaunchAgent runs). It prints only actions and probe-state changes, each with a UTC
  timestamp. Exit 0 when done or outside the hours, 1 when a login failed, 2 when it refused (bad config or arguments).
- `autologin --probe`: prints each target's state (`valid`, `renew`, `expired`, `network`, `unknown: ...`); changes
  nothing and ignores the hours.
- `autologin --login [name]`: logs in now, skipping the probe and the backoff; still only inside the hours.
- `autologin --setup`: one time, opens a visible Chrome on `chrome_profile` at `setup_url` (a blank tab without one);
  sign in to your Google account there and close the window. `--headed` shows the browser on any run, for debugging.
- `autologin-launchagent [--label <label>] [--interval <seconds>] [<plist-path>]`: prints the LaunchAgent plist (or
  writes it to a new file) that runs `autologin` every `interval` seconds (default 120) with absolute paths to `node`,
  the kit, the config and the state folder, logging to `autologin.log` in the state folder
  (`~/.local/share/prosper-agentkit/autologin/`). It installs nothing: copy the file to `~/Library/LaunchAgents/` and
  run `launchctl bootstrap gui/$(id -u) <that file>` yourself. Run it again after moving the kit or `node`.

The self-test is `node tests/autologin.test.mjs` in the kit's repository (fake `aws` and `vault`, a fake clock and
browser driver; nothing real runs).

### Stuckguard

`stuckguard` (the `stuckguard-tools` piece) runs a build or test command so that a hang cannot run for hours
unnoticed. A shell call can lose its own timeout (a harness that moves a long foreground call to the background may
drop it), and a command ending in `| tail` prints nothing until it ends, so silence on stdout cannot tell a hang from a
healthy run.

`stuckguard [--deadline <dur>] [--quiet <dur>] [--dir <path>] [--] <command> [args...]`, or the command line as one
argument (run through `bash -c`). `<dur>` is a whole number with an optional unit: `90s`, `30m`, `2h`; a bare number
is seconds. `--dir` is the folder whose file writes count as activity; it defaults to the current folder.

- The command runs in its own process group. Its stdout and stderr, combined, pass through and are teed to a log in
  `<kit state>/stuckguard/` (`KIT_STATE_DIR`, else `~/.local/share/prosper-agentkit`). That folder is 0700 (an older
  one is fixed on start) and its files 0600, since build output can carry tokens. Each start removes files there older
  than 7 days whose owner pid (in the file name) is not alive, looking at the 500 oldest names at most. When the
  command ends on its own, `stuckguard` exits with its code (128+N for a signal).
- Deadline (`--deadline`, default `STUCKGUARD_DEADLINE`, else `30m`): it snapshots every process of the group to
  `<log>.snapshot.txt` (a ps table, then `jstack <pid>` for a `java` process when `jstack` is on `PATH`, else
  `sample <pid> 3`, else the ps table alone; at most 8 of these, the group leader first, then the processes with the
  most CPU time, and the snapshot notes how many were not sampled; all of them share one 60 s limit, `STUCKGUARD_SNAPSHOT_LIMIT`, and one
  still running then is killed and marked `(timed out)`), sends TERM to the group, KILL after 10 s (`STUCKGUARD_GRACE`), prints
  the last 40 log lines, the snapshot path and the log path, and exits 124.
- Quiet (`--quiet`, default `STUCKGUARD_QUIET`, else `15m`): no new output, the group gaining under 5% of one core of
  CPU time, and no file written under `--dir` (6 levels deep; `.git` and the kit state folder skipped), all for that
  long. The folder is scanned only while output and CPU are idle, at most every 60 s (`STUCKGUARD_SCAN`) and once
  more before calling the command quiet; a scan that takes over 20 s counts as a write. When `--dir` is `/`, the home
  folder or a folder above it, file writes are not watched, because other programs (agent transcripts, logs, caches)
  write there all the time: output and CPU alone decide, and the STUCK notice says so. A hook that wraps
  `cd <dir> && <command>` should pass `<dir>` as `--dir`, since the shell's own folder is often the home folder.
  When quiet, it prints a STUCK notice (pgid, pids, log path, how to inspect or stop it, the time the deadline will
  still kill it), leaves the command running and exits 75, so a caller waiting on a background call is woken. A
  detached enforcer (its own session, immune to hangup) takes over the rest: it keeps teeing the output to the log
  and, at the deadline, snapshots and kills the group, but only when that process group still exists and its leader,
  when alive, is the process `stuckguard` started. It leaves once two reads in a row find the group gone (one failed
  `ps` is not enough), writing an end line to the log.
- TERM, INT or HUP sent to `stuckguard` itself, from just before the command starts, sends TERM to the group and
  exits 128+N. Known limit: KILL cannot be
  caught, so a KILL sent to `stuckguard` before a STUCK exit leaves the group running (it is its own session) with no
  enforcer and no deadline.
- It measures the group every 5 s (`STUCKGUARD_POLL`). A bad duration, a `--dir` that is not a folder or no command
  exits 2.

It signals only its own process group, by pgid, never by name or pattern. A process that leaves the group is outside
it: a daemon that calls `setsid`, or a Gradle daemon that was already running, whose test JVM is not a child of the
command. Killing the group still cancels the client's build, but the snapshot misses that JVM, and a test that hangs
inside such a daemon keeps it busy until the daemon notices the cancel. Run builds that must be snapshotted with
`--no-daemon` (or the tool's equivalent), and give tests their own per-test timeout as well.

`stuckguard --arm [--deadline <dur>] [--quiet <dur>] [--dir <path>]` watches the shell that runs it instead of
running a command, for use as the first statement of a command line: `stuckguard --arm --deadline 20m; ./gradlew test`.
It runs nothing (any other argument, `--` included, exits 2), refuses (exit 2) unless its parent is `bash`, `zsh` or
`sh`, starts a detached watcher on that shell and exits 0 at once. The watcher ends when the shell does. It counts as
activity the CPU time of the shell and its descendants (a ppid walk at each poll), file writes under `--dir` (as
above), and growth of the shell's stdout when that is a regular file. At the deadline, or after the quiet duration
with none (`--quiet 0`: never), it writes a snapshot, prints a `DEADLINE` or `STUCK` line with the snapshot path to
that stdout, and sends TERM to the descendants and then the shell, KILL after the grace. It signals by pid only, only
while the shell's start time is unchanged, and never itself, pid 1, a `claude` or `dch` process (`dch`, `dch-*`,
`<n>-master-dch`, `<n>-cand-dch`), or a `node` process whose script (its first non-option argument) is one of those or
the `claude-code` package's `cli.js`; a `node --test` under a folder whose path holds `claude` or `dch` is not spared.
The walk stops at a spared process: nothing under it is signalled, and its CPU time does not count as activity. A
process that left the tree (a daemon that calls setsid, one reparented to pid 1, a Gradle daemon that was already
running) is not watched, not in the snapshot and not killed. With a `stuckguard.pre` or `stuckguard.post` script (see
Customise), the kit's runner starts stuckguard as a child of its own `sh`, so `--arm` arms on that short-lived `sh`
and its watcher exits quietly when it does: the call is not watched.

The `stuckguard-hook` piece arms `stuckguard` on build and test commands on its own, in every session (subagents and
supervisors alike). A `Bash` call whose command runs `gradlew`, `gradle`, `xcodebuild`, `swift test`,
`node --test`, `npm`/`pnpm`/`yarn test`, `pytest`, `cargo test`, `go test`, `make test` or `mvn test` at a command
position (after `;`, `&&`, `|`, `(` or `$(`, past prefixes such as `env`, `time`, `timeout 600` or `NAME=value`) is
rewritten, through the hook's `updatedInput`, to `<kit bin>/stuckguard --arm --deadline <d> [--dir <path>]; <original>`:

- `<d>` is always `4h`, a backstop. The call's `timeout` and `run_in_background` are not read: a foreground call past
  its timeout moves to the background and finishes there, so the timeout is no reason to kill a long build. Real
  hangs end by the quiet detector (15 m with no CPU, output or file writes).
- `--dir <path>` is the target of a leading `cd <path> &&`, written as the call wrote it. A target holding `$` or a
  backtick gets no `--dir`, since the arm statement would run its substitution a second time.
- `<kit bin>` is written `~/...` when the kit lies under your home folder. Claude Code checks each statement of a
  compound command on its own: the original still meets your own rules (an allow rule for `./gradlew` keeps
  working), and the arm statement meets the rule the `stuckguard-allow` piece ships (the hook needs that piece),
  `Bash(~/.config/prosper/kits/<kit id>/bin/stuckguard --arm *)`. Without that piece, or with the kit elsewhere, the
  arm statement asks for approval like any other command.
- The other fields of the call (timeout, background, description) stay as they were. The hook sets no permission
  decision.
- It passes, unchanged: a command that already names `stuckguard`, a monitor (`*-watch.sh`, `tail -f`, `tail -F`,
  `tail --follow`), any other command, and any input it cannot parse. It never blocks a call.

Two rules for workers that the kit's worker agents (`agents/worker-*.md`, not the read-only haiku one) carry, and
that a `worker-rules.md` of your own should carry too (yours replaces the kit's default text whole):

- Test runs carry a per-test timeout (a Gradle `Test` timeout, a JUnit `Timeout` rule, `node --test --test-timeout`,
  `pytest-timeout`), so one hung test fails instead of stalling the run.
- Never pipe a long build or test run through a filter or `tail` that can hide all of its output: `tee` it to a log
  file and read the log.

The self-tests are `bash tests/stuckguard.test.sh` in the kit's repository (about 90 s; it signals only processes it
started) and `bash tests/stuckguard-hook.test.sh` for the hook.

### Call budget

A worker's cost grows with the square of its length (every call re-reads the whole context), so a long worker should
write what it has and hand off rather than run on. The `callbudget-hook` piece enforces that for subagents whose
`agent_type` is `worker-*` (a `plugin:worker-*` name counts too). Claude Code adds `agent_id` and `agent_type` to a
hook's input only for a subagent's calls; the main session's calls lack them and are never counted or limited, and
other subagent types (`Explore`, `general-purpose`, ...) are left alone.

- Each call of a worker increments its count in `<kit state>/callbudget/<agent_id>` (`KIT_STATE_DIR`, else
  `~/.local/share/prosper-agentkit`; folder 0700) under an exclusive lock, so parallel calls count exactly. A new
  worker's first call deletes count files older than 2 days.
- From call `CALLBUDGET_REMIND` (default 60) every call gets an `additionalContext` reminder: write the HANDOFF
  (what is done, what remains, what was learned) to the deliverable file and report now.
- From call `CALLBUDGET_DENY` (default 80) every call is denied, with a reason naming the HANDOFF step, except a
  `Write` or `Edit` whose `file_path` file name holds `deliverable` or `handoff` (any case), a `Bash` call that is
  one simple command running `todo.py` (no `;`, `&&`, `|`, redirects, backticks or `$(...)` other than a
  `"$(cat <file>)"` argument; leading `NAME=value` words allowed), for the handoff's ledger round, and
  `SubagentHandback`, the subagent's report.
- The budget is cooperative, not a security boundary: a `NAME=value` prefix, a self-made `todo.py` or a source file named `*handoff*` can get past it. It bounds cost for well-behaved workers only.
- A worker resumed with SendMessage keeps its `agent_id` and so its count: past the deny threshold it can only hand
  off. Dispatch a fresh worker for the remaining work rather than resuming a spent one.
- A threshold that is not a positive whole number falls back to its default. Any parse failure, an unreadable count
  file or an `agent_id` that is not a plain name allows the call; a corrupt count starts over at 1.

Rollback: `touch <kit state>/callbudget/OFF` (takes effect on the next tool call, in every session), then switch the
callbudget-hook piece off for new sessions.

The self-test is `bash tests/callbudget.test.sh` in the kit's repository (state in a `mktemp -d` folder).

### One wait per turn

A subagent that sends two or three waits of just under 3 minutes in one turn gets them run one after another. The turn
passes 5 minutes, the prompt cache lapses and the whole context is written again. The `waitguard-hook` piece refuses
the wait that would do that. A `Bash` call is refused when all of these hold:

- It waits: a `sleep`, a loop with a `sleep` in it, or the shell builtin `wait`, also inside `bash -c '...'`. Plain
  `sleep N` counts as N seconds; a call with a loop, a `wait` or a `sleep $N` counts as 180. A command that only names
  the words (`rg sleep file`), a heredoc's text, a job sent off with `&` and a `run_in_background` call do not wait.
- An earlier tool call, of any kind, stands in the same assistant message. The first call of a turn is never refused.
- The seconds since that message was written plus the wait are more than 240, and 300 have not passed yet: by then the
  cache has lapsed and a refusal would save nothing.

So two short sleeps pass, and so do waits that run side by side. The refusal says that the call did not run and asks
for it again as the first call of the next turn, where it passes, and not to stop or report because of it.

- Every subagent is covered, whatever its `agent_type`. The main session's calls carry no `agent_id` and always pass.
- The hook finds the call by its `tool_use_id` in the subagent's transcript, read from its end. It writes nothing.
- A wait inside a script file or in another language is not seen. A loop that would have ended early is counted as 180
  all the same; the cost of such a refusal is one more turn.
- No transcript, a call that is not in it, a broken line or a time in the future lets the call pass.

Rollback: `mkdir -p <kit state>/waitguard && touch <kit state>/waitguard/OFF` (`KIT_STATE_DIR`, else
`~/.local/share/prosper-agentkit`; takes effect on the next tool call, in every session), then switch the
waitguard-hook piece off for new sessions.

The self-test is `bash tests/waitguard.test.sh` in the kit's repository (state in a `mktemp -d` folder).

### Recommended settings

A kit cannot write `env` or other settings keys, so these stay a suggestion you apply by hand. The same block is in
`settings-recommended.example.json` in the kit's config folder. To use it, merge it into `~/.claude/settings.json`
(keep your own keys):

```json
{
  "env": {
    "CLAUDE_CODE_ENABLE_TELEMETRY": "0",
    "DISABLE_ERROR_REPORTING": "1",
    "CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY": "1",
    "DISABLE_NON_ESSENTIAL_MODEL_CALLS": "1",
    "DISABLE_TELEMETRY_OFF": "1",
    "CLAUDE_CODE_ENABLE_AUTO_MODE": "1",
    "CLAUDE_AUTO_BACKGROUND_TASKS": "1",
    "CLAUDE_CODE_SIMPLE_SYSTEM_PROMPT": "1",
    "CLAUDE_CODE_DISABLE_GIT_INSTRUCTIONS": "1",
    "CLAUDE_CODE_DISABLE_AGENT_VIEW": "1",
    "ENABLE_TOOL_SEARCH": "true",
    "ENABLE_CLAUDEAI_MCP_SERVERS": "false",
    "CLAUDE_CODE_AUTO_COMPACT_WINDOW": "300000"
  },
  "permissions": {
    "disableBypassPermissionsMode": "disable",
    "deny": [
      "DesignSync",
      "EnterPlanMode",
      "EnterWorktree",
      "ExitPlanMode",
      "ExitWorktree",
      "NotebookEdit",
      "PublishPlugin",
      "RemoteTrigger",
      "ReportFindings",
      "ShareOnboardingGuide",
      "Workflow"
    ]
  }
}
```

The first five turn off telemetry, error reports, feedback surveys and other non-essential calls. The next seven set
the working style: auto mode, background tasks, the short system prompt, no git instructions, no agent view, tool
search on and claude.ai MCP servers off. The last one sets the auto-compact window: 250000 compacted about twice as often, 300000 is the chosen balance. `disableBypassPermissionsMode`
keeps the bypass-permissions mode from being turned on, so the guards and deny rules always apply. The `deny` list drops built-in tools few sessions call, about 3.4k fewer tokens at every
session start; `EnterPlanMode` and `ExitPlanMode` take plan mode with them. README.md (Startup context) says what each
tool is for: keep the ones you use.

## Remove

Remove the kit in Prosper. It takes out the import line, the hooks, the status line (your own comes back), the
permission rules it added, the tools in its bin folder and the agent files it wrote. Your `local.md` stays, and so do
the three `.example` files, your `removeguard.conf` and `prodguard.conf`, the ledger database and `dch-bridge`'s files in
the kit's state folder, the compaction archives, the memory files `memory.py` wrote, the tokens `mcpbridge` stored in
`~/.config/mcpbridge/` (`mcpbridge --logout <url>` first removes them), your `.pre` and `.post` scripts, an agent file you edited, and any recommended settings you pasted
into `~/.claude/settings.json` by hand (take those out yourself).
