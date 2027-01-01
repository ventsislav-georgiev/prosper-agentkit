# Compaction summaries

- When the compaction hook asks for a shorter summary, follow its instructions: keep in full what binds open or
  in-progress work, the pending tasks, the current work and the next step; replace finished work with the archive line
  it gives you.
- Before reopening or re-dispatching anything the summary does not describe, search the archive it names
  (`rg '<entry id or keyword>' <archive>`).
- When a hook has you make `standing-rules.md` beside the transcript, it holds the user's standing rules, which are loaded
  again after each compaction. Keep it current: a new standing instruction goes in when it is given, one that ended goes
  out. The state of project work does not belong in it.
