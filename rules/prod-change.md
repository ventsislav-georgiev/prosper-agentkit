# Changes that reach production

Most work is low risk: it carries no risk label and nothing here applies, even in a repo where every merge deploys.
This is for a change you judge medium or high risk, or one that hits a trigger below:

- Make the risk call when you plan, on the ledger entry and as a PR label (`risk:medium`, `risk:high`). These are
  high, whatever you judge: migrations, production terraform or k8s layers, auth and money paths, data changes a
  revert cannot undo, cross-team contracts, and any change with neither a rollback nor a backup plan.
- A medium or high PR body has a `## Rollback` section before it is armed: the exact steps, or the flag to turn off, to
  reach the previous state, and how to tell it worked. Next to it: the blast radius, the tests at each level, and what
  to watch after release and for how long, with a monitor armed through the rollout.
- What a revert cannot undo (data migrations, deletes, backfills, schema drops, emails, payments) also needs a backup:
  a snapshot or export taken right before the apply, and the restore step, checked where you can.
- If it goes wrong: flag off or revert first, then fix, then repair the data.
- Never arm or merge a `risk:high` PR yourself; ask the operator with `todo.py ask`, the checklist and the PR link, and
  let them merge. `pr-watch.sh` never merges one (nor a PR touching a `migration/`, `migrations/`, `migrate/`, `prod/` or
  `production/` folder): it logs one `ask the operator:` line and keeps watching until they merge or close it. A
  `risk:medium` PR with no `## Rollback` heading ends the watch with exit 3 until you add one.
