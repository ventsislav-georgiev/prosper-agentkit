#!/bin/sh
''''exec "${0%"${0##*/}"}../../lib/python3" "$0" "$@" # ''' # sh runs this line (lib/python3 picks the interpreter); Python reads a string
__doc__ = """Transactional CLI for Claude Code's memory files — SQLite is the source of truth.

The harness loads `MEMORY.md` off disk and recalls `memory/<name>.md` bodies, so
the files must keep existing: they are GENERATED MIRRORS. Every write lands in
SQLite and re-exports the file it touched; `export` regenerates a whole directory.
The exact bytes of each file live in `raw`, so the first export after an import is
byte-identical and harness recall is unaffected. The database is todo.py's.
"""

import argparse
import hashlib
import json
import os
import re
import signal
import stat
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.dont_write_bytecode = True  # no __pycache__ inside the installed kit folder
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))  # -I leaves the script folder off sys.path
import todo  # noqa: E402  same database, same connection rules

PROJECTS = Path.home() / ".claude" / "projects"
SESSIONS = Path.home() / ".claude" / "memory-sessions"  # one composed folder per named Claude session
SCOPES = ("operator", "repo", "session")
INDEX_CAP = 17_000  # bytes: the "under 17 KB" index rule in the kit's CLAUDE.md
SESSION_NAME = re.compile(r"[^/\x00-\x1f\x7f]{1,100}")
MEMORY_NAME = re.compile(r"[\w.-]{1,200}")  # one path component: a name becomes <name>.md in a folder
FRONTMATTER = re.compile(r"\A---\n(.*?)\n---\n", re.S)
# Two link shapes live in this corpus: the wiki form CLAUDE.md documents and the
# markdown form MEMORY.md actually uses.
LINKS = re.compile(r"\[\[([^\]]+)\]\]|\]\(([\w.-]+)\.md\)")

SCHEMA = """
CREATE TABLE IF NOT EXISTS memories (
  project_slug TEXT NOT NULL,
  name TEXT NOT NULL,          -- file stem; `MEMORY` is the index the harness loads
  description TEXT NOT NULL DEFAULT '',
  type TEXT NOT NULL DEFAULT '',
  body TEXT NOT NULL DEFAULT '',
  raw TEXT NOT NULL,           -- exact file bytes: what export writes back
  updated_at TEXT NOT NULL,
  updated_by TEXT NOT NULL,
  PRIMARY KEY (project_slug, name)
);
CREATE TABLE IF NOT EXISTS memory_links (
  project_slug TEXT NOT NULL,
  src TEXT NOT NULL,
  dst TEXT NOT NULL,
  PRIMARY KEY (project_slug, src, dst)
);
"""


def connect():
    db = todo.connect()
    db.executescript(SCHEMA)
    migrate(db)
    return db


def migrate(db):
    """Add scope and session to a memories table made before them. Idempotent; every existing row becomes repo."""
    if {"scope", "session"} <= {r["name"] for r in db.execute("PRAGMA table_info(memories)")}:
        return
    db.execute("BEGIN IMMEDIATE")
    try:
        cols = {r["name"] for r in db.execute("PRAGMA table_info(memories)")}  # again under the lock: a racing process
        if "scope" not in cols:
            db.execute("ALTER TABLE memories ADD COLUMN scope TEXT NOT NULL DEFAULT 'repo' "
                       "CHECK(scope IN ('operator','repo','session'))")
        if "session" not in cols:
            db.execute("ALTER TABLE memories ADD COLUMN session TEXT")  # the writer's DCH_SESSION, if any
        db.execute("COMMIT")
    except BaseException:
        if db.in_transaction:
            db.execute("ROLLBACK")
        raise


def split_frontmatter(raw):
    m = FRONTMATTER.match(raw)
    return (m.group(1), raw[m.end():]) if m else ("", raw)


def field(front, key):
    m = re.search(rf"^\s*{key}:\s*(.*)$", front, re.M)
    return m.group(1).strip().strip('"').strip("'") if m else ""


def relink(db, slug, name, body):
    db.execute("DELETE FROM memory_links WHERE project_slug=? AND src=?", (slug, name))
    for m in LINKS.finditer(body):
        db.execute("INSERT OR IGNORE INTO memory_links(project_slug,src,dst) VALUES(?,?,?)",
                   (slug, name, m.group(1) or m.group(2)))


def store(db, slug, name, raw, who):
    front, body = split_frontmatter(raw)
    db.execute("""INSERT INTO memories(project_slug,name,description,type,body,raw,updated_at,updated_by)
                  VALUES(?,?,?,?,?,?,?,?)
                  ON CONFLICT(project_slug,name) DO UPDATE SET
                    description=excluded.description, type=excluded.type, body=excluded.body,
                    raw=excluded.raw, updated_at=excluded.updated_at, updated_by=excluded.updated_by""",
               (slug, name, field(front, "description"), field(front, "type"), body, raw, todo.now(), who))
    relink(db, slug, name, body)


def slug_of(directory):
    d = Path(directory).resolve()
    return d.parent.name if d.name == "memory" else d.name


def cwd_slugs(cwd):
    """Claude Code's project folder name for a start directory: every non-alphanumeric character becomes '-'.
    Both the path as given and its resolved form, since the two differ under a symlink (/tmp on macOS)."""
    # shortcut: no handling of Claude Code's hashed names for paths over 200 characters; add it if one shows up.
    out = []
    for p in (os.path.abspath(cwd), str(Path(cwd).resolve())):
        slug = re.sub(r"[^A-Za-z0-9]", "-", p)
        if slug not in out:
            out.append(slug)
    return out


def memory_dir(slug):
    if not name_ok(slug) or slug in (".", ".."):  # a slug is one folder under ~/.claude/projects
        raise SystemExit(f"error: project slug {slug!r} is not a safe folder name")
    return PROJECTS / slug / "memory"


def cmd_import(args):
    who = todo.actor(args)
    d = Path(args.directory)
    slug = args.slug or slug_of(d)
    db = connect()
    db.execute("BEGIN IMMEDIATE")
    try:
        names = []
        for f in sorted(d.glob("*.md")):
            if not name_ok(f.stem):
                print(f"warning: skipped {f.name}: not a safe memory name", file=sys.stderr)
                continue
            store(db, slug, f.stem, f.read_text(), who)
            names.append(f.stem)
        db.execute("COMMIT")
    except BaseException:
        if db.in_transaction:
            db.execute("ROLLBACK")
        raise
    todo.emit({"slug": slug, "imported": len(names)})


def compose(front, name, description, type_, body):
    """Frontmatter the harness already accepts, keeping the keys it wrote itself."""
    origin = field(front, "originSessionId")
    modified = datetime.now(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    return ("---\n"
            f"name: {name}\n"
            f'description: "{description}"\n'
            "metadata: \n"
            f"  node_type: {field(front, 'node_type') or 'memory'}\n"
            f"  type: {type_}\n"
            + (f"  originSessionId: {origin}\n" if origin else "")
            + f"  modified: {modified}\n"
            "---\n" + body)


def name_ok(name):
    return bool(MEMORY_NAME.fullmatch(name))


def usable(rows, where):
    """Rows whose name is a safe file name; any other is skipped with a warning, never written."""
    ok = [r for r in rows if name_ok(r["name"])]
    for r in rows:
        if not name_ok(r["name"]):
            print(f"warning: {where}: skipped memory {r['project_slug']}/{r['name']!r}: not a safe file name", file=sys.stderr)
    return ok


def write_file(slug, name, raw):
    d = memory_dir(slug)
    d.mkdir(parents=True, exist_ok=True)
    (d / f"{name}.md").write_text(raw)


def cmd_write(args):
    if not name_ok(args.name):
        raise SystemExit(f"error: memory name {args.name!r} must match [\\w.-]+ (it becomes a file name)")
    memory_dir(args.slug)  # refuses an unsafe slug before anything is stored
    who = todo.actor(args)
    db = connect()
    body = Path(args.body_file).read_text() if args.body_file else (args.body if args.body is not None else sys.stdin.read())
    row = db.execute("SELECT * FROM memories WHERE project_slug=? AND name=?", (args.slug, args.name)).fetchone()
    front = split_frontmatter(row["raw"])[0] if row else ""
    if args.name == "MEMORY" or args.no_frontmatter:
        raw = body  # the index carries no frontmatter, and neither do a few hand-written notes
    else:
        raw = compose(front, args.name,
                      args.description if args.description is not None else (row["description"] if row else ""),
                      args.type or (row["type"] if row else "project"), body)
    me = os.environ.get("DCH_SESSION") or None
    # A new row defaults to session scope inside a named session whose folder dch already composes (the
    # memory_dir_command key is on), else repo: before the switch a lane's notes stay visible to the others. A rewrite without --scope keeps
    # the row's scope and session, so a ruling or another lane's memory is not pulled into this lane.
    scope = args.scope or (row["scope"] if row else ("session" if me and composed(me) else "repo"))
    session = me if not row else (me or row["session"]) if args.scope else row["session"]
    if scope == "session" and not session:
        raise SystemExit("error: --scope session needs DCH_SESSION")
    db.execute("BEGIN IMMEDIATE")
    try:
        store(db, args.slug, args.name, raw, who)
        db.execute("UPDATE memories SET scope=?, session=? WHERE project_slug=? AND name=?",
                   (scope, session, args.slug, args.name))
        db.execute("COMMIT")
    except BaseException:
        if db.in_transaction:
            db.execute("ROLLBACK")
        raise
    write_file(args.slug, args.name, raw)  # the mirror is regenerated on every write
    todo.emit({"slug": args.slug, "name": args.name, "bytes": len(raw), "scope": scope,
               "file": str(memory_dir(args.slug) / f"{args.name}.md"), "session_dirs": refresh_writer(db)})


def cmd_promote(args):
    db = connect()
    row = db.execute("SELECT scope, session FROM memories WHERE project_slug=? AND name=?", (args.slug, args.name)).fetchone()
    if not row:
        raise SystemExit(f"error: no memory {args.name!r} for {args.slug}")
    session = row["session"] or os.environ.get("DCH_SESSION") or None
    if args.scope == "session" and not session:
        raise SystemExit("error: --scope session needs DCH_SESSION or a row written by a session")
    db.execute("UPDATE memories SET scope=?, session=? WHERE project_slug=? AND name=?",
               (args.scope, session, args.slug, args.name))
    todo.emit({"slug": args.slug, "name": args.name, "scope": {"from": row["scope"], "to": args.scope},
               "session": session, "session_dirs": refresh_writer(db)})


def composed(me):
    """(folder, marker) for every composed folder that belongs to session `me` (by Claude or dch name)."""
    found = []
    for marker in sorted(SESSIONS.glob("*/.layers.json")) if SESSIONS.is_dir() else ():
        try:
            m = json.loads(marker.read_text())
        except (OSError, ValueError) as e:
            print(f"warning: {marker}: {e}", file=sys.stderr)
            continue
        if me in (m.get("session"), m.get("dch")):
            found.append((marker.parent, m))
    return found


def refresh_writer(db):
    """Re-export the composed folders of the writing session (DCH_SESSION) that already exist. Never fails the write."""
    me = os.environ.get("DCH_SESSION")
    if not me:
        return []
    done = []
    for d, m in composed(me):
        try:
            export_session(db, m["session"], m.get("dch"), m["repo"])
            done.append(str(d))
        except Exception as e:  # the row is committed; a stale folder is refreshed at the next launch
            print(f"warning: {d}: {e}", file=sys.stderr)
    return done


def cmd_get(args):
    db = connect()
    row = db.execute("SELECT * FROM memories WHERE project_slug=? AND name=?", (args.slug, args.name)).fetchone()
    if not row:
        raise SystemExit(f"error: no memory {args.name!r} for {args.slug}")
    sys.stdout.write(row["raw"] if args.raw else row["body"])


def cmd_search(args):
    db = connect()
    sql = "SELECT project_slug, name, description, type FROM memories WHERE (name LIKE ? OR description LIKE ? OR body LIKE ?)"
    like = f"%{args.query}%"
    params = [like, like, like]
    if args.slug:
        sql += " AND project_slug=?"
        params.append(args.slug)
    todo.emit([dict(r) for r in db.execute(sql + " ORDER BY project_slug, name LIMIT ?", params + [args.limit])])


def cmd_delete(args):
    db = connect()
    n = db.execute("DELETE FROM memories WHERE project_slug=? AND name=?", (args.slug, args.name)).rowcount
    db.execute("DELETE FROM memory_links WHERE project_slug=? AND src=?", (args.slug, args.name))
    if not n:
        raise SystemExit(f"error: no memory {args.name!r} for {args.slug}")
    cmd_export(argparse.Namespace(directory=str(memory_dir(args.slug)), slug=args.slug, check=False, session=None))
    refresh_writer(db)


def cmd_export(args):
    """Rewrite the directory from the database. A file with no row is ARCHIVED, never deleted."""
    if args.session:
        if not args.repo:
            raise SystemExit("error: export --session needs --repo")
        todo.emit(export_session(connect(), args.session, args.dch, args.repo))
        return
    if not args.directory and not args.slug:
        raise SystemExit("error: export needs a directory or --slug")
    db = connect()
    d = Path(args.directory) if args.directory else memory_dir(args.slug)
    slug = args.slug or slug_of(d)
    rows = db.execute("SELECT project_slug, name, raw FROM memories WHERE project_slug=? ORDER BY name",
                      (slug,)).fetchall()
    if not rows:
        raise SystemExit(f"error: no memories for slug {slug!r}")
    if not args.check:  # --check writes nothing: a missing directory just means every row differs
        d.mkdir(parents=True, exist_ok=True)
    rows = usable(rows, "export")
    kept, changed = set(), []
    for r in rows:
        f = d / f"{r['name']}.md"
        kept.add(f.name)
        if not f.exists() or f.read_text() != r["raw"]:
            changed.append(f.name)
            if not args.check:
                f.write_text(r["raw"])
    orphans = [f.name for f in d.glob("*.md") if f.name not in kept]
    if not args.check:
        archive(d, orphans, d.parent / "memory-archive")
    todo.emit({"slug": slug, "directory": str(d), "files": len(rows),
               "differed" if args.check else "rewritten": changed, "orphans": orphans})


def archive(d, names, to):
    if names:
        to.mkdir(parents=True, exist_ok=True)
        for name in names:
            (d / name).rename(to / name)


def session_folder(name):
    """~/.claude/memory-sessions/<name>/, created; refused unless the name is one safe path component."""
    if not SESSION_NAME.fullmatch(name) or name.startswith(".") or ".." in name:
        raise ValueError(f"bad session name {name!r}")
    d = SESSIONS / name
    d.mkdir(parents=True, exist_ok=True)
    st = os.lstat(d)
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():  # lstat: a symlink is not a dir here
        raise ValueError(f"{d} is not a directory this user owns")
    return d


def export_session(db, session, dch, repo):
    """Compose one session's folder: the files of three layers (operator rows of every slug, this repo's repo
    rows, this session's rows of every slug) and a MEMORY.md under INDEX_CAP listing them in that priority."""
    d = session_folder(session)
    names = [n for n in (session, dch) if n]
    cols = "project_slug, name, description, raw, scope, updated_at"
    q = f" AND name != 'MEMORY' ORDER BY updated_at DESC, project_slug, name"
    layers = [
        ("Operator rulings", db.execute(f"SELECT {cols} FROM memories WHERE scope='operator'" + q).fetchall()),
        ("This session", db.execute(f"SELECT {cols} FROM memories WHERE scope='session' AND session IN "
                                    f"({','.join('?' * len(names))})" + q, names).fetchall()),
        # No hit counts are recorded, so "by use" is by most recent update.
        ("This repo, latest first", db.execute(f"SELECT {cols} FROM memories WHERE scope='repo' AND project_slug=?" + q,
                                               (repo,)).fetchall()),
    ]
    layers = [(t, usable(rs, f"session {session}")) for t, rs in layers]  # one bad row never fails the compose
    rows = [r for _, rs in layers for r in rs]
    # Unique file names: a name held by one row stays bare; on a clash the repo's own row keeps it and
    # every other row gets ~<first 8 hex of sha1(its slug)>.
    count = {}
    for r in rows:
        count[r["name"]] = count.get(r["name"], 0) + 1

    def stem(r):
        if count[r["name"]] == 1 or r["project_slug"] == repo:
            return r["name"]
        return f"{r['name']}~{hashlib.sha1(r['project_slug'].encode()).hexdigest()[:8]}"

    lines_of = {}  # slug -> {name: that slug's own index line}

    def line(r, s):
        if r["project_slug"] not in lines_of:
            idx = db.execute("SELECT raw FROM memories WHERE project_slug=? AND name='MEMORY'",
                             (r["project_slug"],)).fetchone()
            lines_of[r["project_slug"]] = {m.group(2): l for l in (idx["raw"].splitlines() if idx else ())
                                           if l.startswith("- [") for m in [LINKS.search(l)] if m and m.group(2)}
        own = lines_of[r["project_slug"]].get(r["name"])
        if own:
            return own.replace(f"]({r['name']}.md)", f"]({s}.md)")
        return f"- [{r['name']}]({s}.md) — {r['description']}"

    head = (f"> Composed by memory.py for session {session}: operator rulings, this session's memories, then "
            f"{repo} by latest update. Every listed file is here; `memory.py search` finds the rest.\n")
    out, size, listed, kept, changed = [head], len(head.encode()), 0, set(), []
    for title, rs in layers:
        part = [f"\n## {title}\n"]
        for r in rs:
            s = stem(r)
            f = d / f"{s}.md"
            try:
                if not f.exists() or f.read_text() != r["raw"]:
                    f.write_text(r["raw"])
                    changed.append(f.name)
            except OSError as e:  # skip the row, keep composing: the session still gets every other memory
                print(f"warning: session {session}: skipped {f.name}: {e}", file=sys.stderr)
                continue
            kept.add(f.name)
            ln = line(r, s) + "\n"
            grow = len(ln.encode()) + (len(part[0].encode()) if len(part) == 1 else 0)
            if size + grow <= INDEX_CAP:
                part.append(ln)
                size += grow
                listed += 1
        if len(part) > 1:
            out.extend(part)
    index = "".join(out)
    kept.add("MEMORY.md")
    f = d / "MEMORY.md"
    if not f.exists() or f.read_text() != index:
        f.write_text(index)
        changed.append("MEMORY.md")
    orphans = sorted(f.name for f in d.glob("*.md") if f.name not in kept)
    archive(d, orphans, SESSIONS / ".archive" / session)
    (d / ".layers.json").write_text(json.dumps({"session": session, "dch": dch, "repo": repo}) + "\n")
    return {"directory": str(d), "repo": repo, "files": len(rows), "listed": listed, "index_bytes": len(index.encode()),
            "layers": {t: len(rs) for t, rs in layers}, "rewritten": changed, "orphans": orphans}


def cmd_session_dir(args):
    """dch's memory_dir_command: compose the folder and print its path; any failure prints an empty line."""
    if not os.path.isabs(args.cwd):
        raise ValueError("--cwd must be absolute")
    db = connect()
    db.execute("PRAGMA busy_timeout=2000")  # dch waits 5 s in all
    slugs = cwd_slugs(args.cwd)
    repo = next((s for s in slugs if db.execute("SELECT 1 FROM memories WHERE project_slug=? LIMIT 1", (s,)).fetchone()),
                slugs[-1])
    d = export_session(db, args.session, args.dch, repo)["directory"]
    signal.alarm(0)  # the answer is ready: no late alarm may add a line or change the exit code
    print(d)


def session_dir_main(argv):
    def give_up(*_):
        # Answer and exit from the handler itself: the alarm can land inside the except branch below
        # (it interrupts SQLite's busy wait), where a raise would skip the empty line (QA n2 on 32137cc).
        sys.stdout.write("\n")
        sys.stdout.flush()
        sys.stderr.write("memory.py session-dir: took over 4 s\n")
        os._exit(1)
    try:
        signal.signal(signal.SIGALRM, give_up)
        signal.alarm(4)
        args = parser().parse_args(argv)
        args.func(args)
        signal.alarm(0)
    except BaseException as e:  # argparse exits too: dch reads an empty first line as "use the default"
        signal.alarm(0)  # first: a late alarm inside this branch would swallow the empty line
        print()
        print(f"memory.py session-dir: {e!r}", file=sys.stderr)
        sys.exit(1)


# ---- classify: a review list of operator-scope candidates (never promotes) ----------------------------
# Rule-based, no network, no model: a row is an operator ruling that applies beyond its repo when its name or
# description carries a ruling marker and none of its repo's own vocabulary (see classify_row).
RULING = re.compile(r"\b(operator|owner|user (?:wants|lets|asked)|rul(?:e|es|ing|ings)|standing|never|always|"
                    r"without asking|no ask|unasked|do not|don't|must|on (?:their|the operator's) word)\b", re.I)
GENERAL = re.compile(r"\b(prs?|pull requests?|review(?:s|er|ers)?|workers?|worktrees?|slack|ledger|classifier|peers?|"
                     r"sessions?|supervisors?|questions?|auto-merge|commits?|push(?:es)?|ci|memor(?:y|ies)|"
                     r"(?:sub)?agents?|drafts?|merges?|ask(?:ing)?|tests?|qa|entr(?:y|ies)|tickets?|messages?)\b", re.I)
STACK = re.compile(r"\b(terraform|tfvars|kubectl|k8s|gke|cloud ?sql|cloud run|jira|xctest|xcuitest|xcode|swift|swiftpm|"
                   r"sims?|simulators?|app store|wrangler|cnpg|vertex|azure|gcloud|nginx|cilium|postgres|safari|"
                   r"macos|ios|linux|staging|prod|production|betas?|stable|appcast|notar\w*|pvc|e2e\w*)\b", re.I)
IDENT = re.compile(r"\b(?!oq-)[a-z]+-?\d+[a-z]?\b|\b\d{1,3}(?:\.\d{1,3}){3}\b|\bv\d+\.\d+", re.I)
STOP = set("the a an and or of to in on for by is are be it its at as with from this that not no never always only "
           "when what who own my me i we our their them they via per each every any all one two use run new than "
           "then so do does done get gets has have had was were operator user ask without work mine make need".split())


def repo_terms(slug, prefix):
    """The repo's own words: the slug's folders after the shared home prefix and the first folder below it."""
    rest = [t for t in slug[len(prefix):].lower().split("-") if t]
    rest = rest[1:] if len(rest) > 1 else rest
    return {t for t in rest if len(t) >= 3} | ({"-".join(rest)} if len(rest) > 1 else set())


def local_hits(text, terms):
    low = text.lower()
    hits = {t for t in terms if re.search(rf"(?<![\w-]){re.escape(t)}(?![\w-])", low)}
    hits |= {m.group(0).lower() for m in STACK.finditer(text)}
    hits |= {m.group(0).lower() for m in IDENT.finditer(text)}
    return hits


def classify_row(r, terms):
    """yes / no / unsure, and the signals behind it."""
    head = r["name"].replace("-", " ").replace("_", " ") + " — " + r["description"]
    ruling = bool(RULING.search(head)) or r["type"] == "user"
    lh = local_hits(head, terms)
    lb = local_hits(r["body"], terms) - lh
    gen = {m.group(0).lower() for m in GENERAL.finditer(head)}
    why = (["ruling marker" if ruling else "no ruling marker"]
           + ([f"repo words: {', '.join(sorted(lh))}"] if lh else [])
           + ([f"body repo words: {len(lb)}"] if len(lb) >= 3 else [])
           + ([f"workflow words: {', '.join(sorted(gen))}"] if gen else []))
    if not terms:  # a home-level memory already speaks beyond any one repo
        return ("yes" if ruling else "unsure"), why
    if ruling and not lh:
        return ("yes" if len(lb) < 3 else "unsure"), why
    if ruling:
        return ("unsure" if len(gen) >= 2 else "no"), why
    return ("unsure" if not lh and gen else "no"), why


def words(r):
    out = set()
    for w in re.findall(r"[a-z0-9]+", (r["name"].replace("-", " ") + " " + r["description"]).lower()):
        w = re.sub(r"(ing|ed|s)$", "", w) if len(w) > 4 else w
        if len(w) >= 3 and w not in STOP and not w.isdigit():
            out.add(w)
    return out


def dedupe(rows, threshold=0.19, shared=3):
    """Groups of rows from different slugs whose name and description share most of their words (Jaccard)."""
    parent = list(range(len(rows)))

    def root(i):
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i
    ws = [words(r) for r in rows]
    for i in range(len(rows)):
        for j in range(i + 1, len(rows)):
            if rows[i]["slug"] == rows[j]["slug"]:
                continue
            both = len(ws[i] & ws[j])
            if both >= shared and both / len(ws[i] | ws[j]) >= threshold:
                parent[root(j)] = root(i)
    groups = {}
    for i in range(len(rows)):
        groups.setdefault(root(i), []).append(i)
    return [g for g in groups.values() if len(g) > 1]


def cmd_classify(args):
    """Read candidate rows (TSV: match, slug, name, type, description) and write a markdown review list.
    Read-only: the database is opened with mode=ro and nothing is promoted."""
    lines = [l.split("\t") for l in Path(args.candidates).read_text().splitlines() if l.strip()]
    if lines and lines[0][:3] == ["match", "slug", "name"]:
        lines = lines[1:]
    db = todo.open_ro(todo.db_path())
    rows = []
    for n, cols in enumerate(lines, 1):
        if len(cols) < 5:
            raise SystemExit(f"error: {args.candidates}:{n}: expected 5 tab-separated columns")
        match, slug, name, type_, desc = cols[:5]
        got = db.execute("SELECT body FROM memories WHERE project_slug=? AND name=?", (slug, name)).fetchone()
        rows.append({"match": match, "slug": slug, "name": name, "type": type_, "description": desc,
                     "body": got["body"] if got else "", "missing": not got})
    db.close()
    prefix = os.path.commonprefix([r["slug"] for r in rows]) if len({r["slug"] for r in rows}) > 1 else ""
    if any(r["slug"][len(prefix):len(prefix) + 1] not in ("", "-") for r in rows):
        prefix = prefix[:prefix.rfind("-")]  # whole folders only
    for r in rows:
        r["verdict"], r["why"] = classify_row(r, repo_terms(r["slug"], prefix))
    groups = dedupe(rows)
    group_of = {i: k for k, g in enumerate(groups, 1) for i in g}
    count = {v: sum(r["verdict"] == v for r in rows) for v in ("yes", "unsure", "no")}

    def item(i):
        r = rows[i]
        dup = f" [same as group {group_of[i]}]" if i in group_of else ""
        miss = " [no row in the database: name and description only]" if r["missing"] else ""
        return (f"- [ ] `{r['slug']}` / `{r['name']}` ({r['type']}){dup}{miss}\n"
                f"  {r['description']}\n  why: {'; '.join(r['why'])}\n")
    out = [f"# Operator-scope candidates: review list\n\n"
           f"{len(rows)} rows from {Path(args.candidates).name}: yes {count['yes']}, unsure {count['unsure']}, "
           f"no {count['no']}; {len(groups)} groups of rows that say the same thing in different repos.\n\n"
           "Nothing has been promoted. Tick what is an operator ruling that applies beyond its repo, then run "
           "`memory.py promote --scope operator -- <slug> <name>` for each (one row per duplicate group).\n"]
    out.append("\n## Same wording in different repos\n")
    for k, g in enumerate(groups, 1):
        out.append(f"\n### Group {k}\n\n" + "".join(f"- `{rows[i]['slug']}` / `{rows[i]['name']}` "
                                                     f"({rows[i]['verdict']}): {rows[i]['description']}\n" for i in g))
    for v, title in (("yes", "Yes: ruling, no repo words"), ("unsure", "Unsure"), ("no", "No: repo facts")):
        out.append(f"\n## {title}\n\n" + "".join(item(i) for i, r in enumerate(rows) if r["verdict"] == v))
    text = "".join(out)
    if args.out:
        Path(args.out).write_text(text)
        todo.emit({"rows": len(rows), **count, "groups": len(groups), "out": args.out})
    else:
        sys.stdout.write(text)


# ---- session-sweep: retire composed folders no dch session holds ------------------------------------
def dch_rows(*argv):
    """The JSON rows `$DCH_BIN <argv>` prints (dch on PATH by default), or None when dch cannot be read."""
    prog = os.environ.get("DCH_BIN") or "dch"
    try:
        p = subprocess.run([prog, *argv], capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError) as e:
        print(f"warning: {prog} {' '.join(argv)}: {e}", file=sys.stderr)
        return None
    out = p.stdout.strip()
    if p.returncode != 0 or not out:
        print(f"warning: {prog} {' '.join(argv)}: exit {p.returncode}, {len(out)} bytes", file=sys.stderr)
        return None
    try:
        rows = json.loads(out)
    except ValueError:
        try:
            rows = [json.loads(l) for l in out.splitlines() if l.strip()]  # NDJSON
        except ValueError:
            print(f"warning: {prog} {' '.join(argv)}: not JSON", file=sys.stderr)
            return None
    return rows if isinstance(rows, list) and all(isinstance(r, dict) for r in rows) else None


def held_names(rows):
    """Every name a session row can hold a composed folder by: dch name, alias, Claude (harness or agent) name,
    and the folder dch handed Claude."""
    out = set()
    for r in rows:
        agent = r.get("agent") if isinstance(r.get("agent"), dict) else {}
        for v in (r.get("name"), r.get("alias"), r.get("harness"), agent.get("name")):
            if isinstance(v, str) and v:
                out.add(v)
        if isinstance(r.get("memory_dir"), str) and r["memory_dir"]:
            out.add(Path(r["memory_dir"]).name)
    return out


def cmd_session_sweep(args):
    """Move composed folders that no live (`dch --ls-json`) and no History (`dch --history --json`) session
    holds to .archive/. Archives nothing when either list cannot be read; never deletes."""
    live, history = dch_rows("--ls-json"), dch_rows("--history", "--json")
    if live is None or history is None:
        raise SystemExit("error: could not read dch's live sessions and History; archived nothing")
    # QA v1090 n1: a dch answering [] (or a list without the caller) would move every live session's folder
    me = os.environ.get("DCH_SESSION") or ""
    if not live or (me and me not in held_names(live)):
        raise SystemExit(f"error: dch's live list is empty or lacks this session ({me or 'no DCH_SESSION'}); archived nothing")
    held = held_names(live) | held_names(history)
    kept, retired = [], []
    for d in sorted(SESSIONS.iterdir()) if SESSIONS.is_dir() else ():
        st = os.lstat(d)
        if d.name.startswith(".") or not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
            continue
        try:
            m = json.loads((d / ".layers.json").read_text())
        except (OSError, ValueError):
            m = {}
        names = {d.name} | {v for v in (m.get("session"), m.get("dch")) if isinstance(v, str)}
        (kept if names & held else retired).append(d)
    moved = []
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    for d in retired:
        to = SESSIONS / ".archive" / f"{d.name}@{stamp}"  # .archive/<name>/ already holds the folder's orphans
        n = 1
        while to.exists():
            n += 1
            to = SESSIONS / ".archive" / f"{d.name}@{stamp}-{n}"
        if not args.dry_run:
            to.parent.mkdir(parents=True, exist_ok=True)
            d.rename(to)
        moved.append({"folder": str(d), "to": str(to)})
    todo.emit({"dry_run": args.dry_run, "would_move" if args.dry_run else "moved": moved,
               "kept": [d.name for d in kept]})


def parser():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="command", required=True)

    q = sub.add_parser("import")
    q.add_argument("directory")
    q.add_argument("--slug")
    q.add_argument("--actor")
    q.set_defaults(func=cmd_import)

    q = sub.add_parser("write")
    q.add_argument("slug")
    q.add_argument("name")
    q.add_argument("--body")
    q.add_argument("--body-file")
    q.add_argument("--description")
    q.add_argument("--type", choices=("user", "feedback", "project", "reference"))
    q.add_argument("--no-frontmatter", action="store_true")
    q.add_argument("--scope", choices=SCOPES, help="new rows: session when DCH_SESSION is set, else repo")
    q.add_argument("--actor")
    q.set_defaults(func=cmd_write)

    q = sub.add_parser("promote", help="change one memory's scope")
    q.add_argument("slug")
    q.add_argument("name")
    q.add_argument("--scope", choices=SCOPES, required=True)
    q.set_defaults(func=cmd_promote)

    q = sub.add_parser("session-dir", help="compose ~/.claude/memory-sessions/<session>/ and print its path")
    q.add_argument("--session", required=True, help="the Claude session name: the folder name")
    q.add_argument("--dch", help="the dch session name (DCH_SESSION) rows were written under")
    q.add_argument("--cwd", required=True, help="absolute start directory: picks the repo slug")
    q.set_defaults(func=cmd_session_dir)

    q = sub.add_parser("classify", help="review list of operator-scope candidates (reads only, never promotes)")
    q.add_argument("candidates", help="TSV: match, slug, name, type, description")
    q.add_argument("--out", help="write the markdown here (default stdout)")
    q.set_defaults(func=cmd_classify)

    q = sub.add_parser("session-sweep", help="archive composed folders no live or History dch session holds")
    q.add_argument("--dry-run", action="store_true", help="list what would move, move nothing")
    q.set_defaults(func=cmd_session_sweep)

    q = sub.add_parser("get")
    q.add_argument("slug")
    q.add_argument("name")
    q.add_argument("--raw", action="store_true")
    q.set_defaults(func=cmd_get)

    q = sub.add_parser("search")
    q.add_argument("query")
    q.add_argument("--slug")
    q.add_argument("--limit", type=int, default=40)
    q.set_defaults(func=cmd_search)

    q = sub.add_parser("delete")
    q.add_argument("slug")
    q.add_argument("name")
    q.set_defaults(func=cmd_delete)

    q = sub.add_parser("export")
    q.add_argument("directory", nargs="?")
    q.add_argument("--slug")
    q.add_argument("--check", action="store_true", help="report differences, write nothing")
    q.add_argument("--session", help="compose this session's folder instead (needs --repo)")
    q.add_argument("--dch", help="with --session: the dch session name")
    q.add_argument("--repo", help="with --session: the repo slug")
    q.set_defaults(func=cmd_export)
    return p


if __name__ == "__main__":
    if sys.argv[1:2] == ["session-dir"]:
        session_dir_main(sys.argv[1:])
        sys.exit(0)
    args = parser().parse_args()
    args.func(args)
