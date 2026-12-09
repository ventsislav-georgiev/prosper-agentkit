# Controlling Prosper

The Prosper app on this Mac has a control CLI: `ProsperApp ctl <command> [--json '<args object>']`. `ProsperApp` is the
binary inside Prosper.app (`Contents/MacOS/ProsperApp`); run it by that path unless it is on your PATH. It talks to the
running app and prints one JSON reply: exit 0 on success, 1 on an error reply or bad usage, 2 when Prosper is not running.

Use it to look at or drive Prosper's Agent Sessions: start a session, read or talk to another one, resume from History,
search its X-ray, switch layouts, change a setting. Do not drive the UI by other means when a command exists.

- Look a command up before its first use: `ProsperApp ctl describe --json '{"command":"sessions.resume"}'` prints its
  summary, arguments and whether it changes state. That is the truth; this text only names the common commands. An
  unknown name returns every command's name. Plain `describe` prints all of them in full (about 29 KB); a Prosper that
  answers "unknown argument 'command' for describe" predates the lookup, so run plain `describe` there.
- Common commands: `sessions.list`, `sessions.new`, `sessions.say`, `sessions.wait`, `sessions.transcript`,
  `sessions.history`, `sessions.resume`, `sessions.get`, `xray.search`, `xray.ref`, `layout.set`, `layouts.list`,
  `layouts.switch`.
- Reads (`mutates: false`) always work. Changing commands are refused with "agent control is off in Settings" while
  Settings, General, "Let agents control Prosper" is off: tell the person, do not try to work around it.
- Every change shows a notice with Undo (where an undo exists; `sessions.say`, `sessions.stop`, `sessions.restart`,
  `sessions.resume`, `actions.run` and `layouts.delete` have none, and `layouts.delete` is final). `ProsperApp ctl log`
  lists the recent changes. Secrets are never readable through it.
- `sessions.say` and the `prompt` of `sessions.new` refuse text that starts with `/` or `!`, and hidden characters.
- Arguments are checked before the command runs: an unknown, missing or mistyped one is an error naming it.
- A session is named by its dch name or shown title (`sessions.list`); a History record by its id (`sessions.history`).
- `sessions.say` needs the target session idle. `sessions.wait` without `changed:true` answers at once when the session is
  already idle: always pass `changed:true` right after `sessions.say`. It returns
  `{reached, state}`, `{ended}` when the session ended first, and an error on timeout.
- `sessions.prompt` shows the question a blocked session waits on. Answering it stays with the person.
