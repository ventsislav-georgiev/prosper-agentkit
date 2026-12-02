"""Worker tokens and dollars per ledger entry and tier, plus each main session's share, as JSON (schema 1).

spend-report.py entries --since T [--until T] --json [--out FILE]; T is 'YYYY-MM-DD HH:MM' (local) or 12h / 7d back.
A worker is tied to an entry by exactly one `todo.py set-status <project> <id> ... --fork` claim in its own tool calls,
else by exactly one #id in its meta description (project from "[tier] <project> #<id>", else from the parent
session's own todo.py calls naming that id, else the one project they all name); anything else is unattributed.
"""
import argparse, glob, hashlib, json, os, re, sqlite3, sys, tempfile, time
from collections import defaultdict
from datetime import datetime
from functools import partial
from multiprocessing import Pool

from cache import add_call, compacted, ts, ROOT
from expiry import rewrite_usd
from report import cost, ledger_uri

CLAIM = re.compile(r'todo\.py\s+set-status\s+([\w.-]+)\s+#?(\d+)\b([^"\n]*)')
WORKER = re.compile(r'--worker\s+([\w.-]+/[\w.-]+)')
REF = re.compile(r'todo\.py\s+[\w-]+\s+(\w[\w.-]*)\s+#?(\d+)\b')
DESC = re.compile(r'#(\d{2,5})\b')
LEAD = re.compile(r'^\s*\[([^\]]+)\]\s+([\w.-]+)\s+#(\d+)\b')
CWD = re.compile(r'"cwd":"((?:[^"\\]|\\.)*)"')
# a peer message that only thanks or agrees (the spend review's ack heuristic): short and opening with one of these
PEER = re.compile(r'<cross-session-message\b[^>]*>\s*(.*?)\s*</cross-session-message>', re.S)
ACK = re.compile(r'^(thanks|thank you|ack|acknowledged|agreed|got it|noted|understood|ok|okay|confirmed|great|perfect|sounds good)\b', re.I)


def when(s):
    m = re.fullmatch(r"(\d+)([hd])", s)
    if m:
        return time.time() - int(m.group(1)) * (3600 if m.group(2) == "h" else 86400)
    try:
        return datetime.strptime(s, "%Y-%m-%d %H:%M").timestamp()
    except ValueError:
        raise argparse.ArgumentTypeError(f"not 'YYYY-MM-DD HH:MM' or <n>h/<n>d: {s}")


def iso(t):
    return datetime.fromtimestamp(t).astimezone().isoformat(timespec="seconds")


def waste(calls, start, end, side, acks=()):
    """For stats: in-window compaction gaps (s, main calls) and the list-price $ of the calls they were seen on
    (compaction_usd), cache-expiry rewrite $ (expiry.py's rule), peak context, the $ of in-window calls with a context
    of 200k or more (over_200k_usd), and the $ of the first main call at or after each in-window ack time (and before end), a call
    counted once however many acks it follows (ack_usd)."""
    gaps, exp, peak, prev, comp, over, replies = [], 0.0, 0, None, 0.0, 0.0, set()
    order = sorted(calls, key=lambda c: c[1])
    for mid, t, i, cw, cw1, cr, out, model, sd, tools in order:
        tot = i + cw + cr
        if start <= t < end:
            peak = max(peak, tot)
            over += cost(model, i, cw, cw1, cr, out) if tot >= 200000 else 0
        if sd and not side:
            continue
        if prev and start <= t < end:
            if compacted(prev[1], tot):
                gaps.append(t - prev[0])
                comp += cost(model, i, cw, cw1, cr, out)
            exp += rewrite_usd(prev, t, tot, cw, cw1, cr, model) or 0
        prev = (t, tot)
    own = [c for c in order if side or not c[8]]
    for a in acks:
        if start <= a < end:
            c = next((c for c in own if a <= c[1] < end), None)   # shortcut: linear scan; bisect if ack counts grow large
            if c:
                replies.add(c[0])
    ack = sum(cost(c[7], *c[2:7]) for c in own if c[0] in replies)
    return {"compactions": gaps, "expiry_usd": exp, "peak": peak, "compaction_usd": comp, "over_200k_usd": over, "ack_usd": ack}


def acks(line):
    """The time of each ack-only peer message in one user line."""
    try:
        o = json.loads(line)
    except ValueError:
        return []
    c = (o.get("message") or {}).get("content")
    text = c if isinstance(c, str) else " ".join(x.get("text", "") for x in (c or []) if isinstance(x, dict))
    return [ts(o.get("timestamp") or "") or 0] * sum(1 for b in PEER.findall(text) if len(b) < 300 and ACK.match(b))


def fold(path, side, st, whole):
    """Read the transcript from byte st["off"] on into st, the window-free facts one() needs: calls (cache.py's rows),
    claims or references, names, the start folder and the times of ack-only peer messages. A last line not yet ended
    is left for the next read unless whole (no cache: nothing reads on from here)."""
    calls = st["calls"]
    found = {tuple(x) for x in st["found"]}
    with open(path, "rb") as f:
        f.seek(st["off"])
        for raw in f:
            if not raw.endswith(b"\n") and not whole:
                break
            st["off"] += len(raw)
            line = raw.decode(errors="replace")
            add_call(calls, line, side)
            if st["cwd"] is None and '"cwd":"' in line:
                m = CWD.search(line)
                try:
                    st["cwd"] = m and json.loads('"' + m[1] + '"')
                except ValueError:   # an odd escape: no start folder rather than a failed read (QA INFO 3 on 75c0d69)
                    pass
            if "cross-session-message" in line and '"type":"user"' in line:
                st["acks"] += acks(line)
            if '"tool_use"' in line:
                if side:
                    found |= {(m[1], m[2], (WORKER.search(m[3]) or [None, None])[1]) for m in CLAIM.finditer(line) if "--fork" in m[3]}
                else:
                    found |= {m.groups() for m in REF.finditer(line)}
            elif line.startswith(('{"type":"custom-title"', '{"type":"agent-name"')):
                try:
                    o = json.loads(line)
                except ValueError:
                    continue
                st["name"][o["type"]] = o.get("customTitle") or o.get("agentName") or st["name"].get(o["type"])
    st["found"] = sorted(found, key=str)


def one(path, start, end, cache=None):
    """One transcript: its in-window calls, the claims (worker) or entry references (main) in its tool calls, its name,
    and for stats its start folder, waste and in-window ack-only peer messages. With a cache folder the facts read so
    far are kept per transcript and only lines appended since are read (a transcript is append-only; another inode or
    a shorter file is read again from the start)."""
    side = "/subagents/" in path
    try:
        info = os.stat(path)
    except OSError:
        info = None
    fresh = {"ino": info and info.st_ino, "off": 0, "calls": {}, "found": [], "name": {}, "cwd": None, "acks": []}
    st, keep = fresh, None
    if cache and info:
        keep = os.path.join(cache, hashlib.sha256(path.encode()).hexdigest()[:32] + ".json")
        try:
            with open(keep) as f:
                old = json.load(f)
            if old.get("path") == path and old.get("ino") == info.st_ino and old.get("off", 1 << 62) <= info.st_size:
                st = old
                for row in st["calls"].values():
                    row[8] = set(row[8])
        except (OSError, ValueError, KeyError, TypeError, IndexError):
            st = fresh
    off = st["off"]
    try:
        fold(path, side, st, keep is None)
    except OSError:
        pass
    if keep and st["off"] != off:
        try:
            os.makedirs(cache, exist_ok=True)
            fd, tmp = tempfile.mkstemp(dir=cache, prefix=".scan-")
            with os.fdopen(fd, "w") as f:
                json.dump({**st, "path": path}, f, default=list)
            os.replace(tmp, keep)
        except OSError:   # a cache that cannot be written only costs speed
            pass   # shortcut: entries of transcripts gone or out of every window are never pruned; prune by age if it grows
    calls = [(k, *v) for k, v in st["calls"].items()]
    extra = waste(calls, start, end, side, st["acks"])
    extra.update(cwd=st["cwd"], acks=sum(1 for t in st["acks"] if start <= t < end))
    calls = [c for c in calls if start <= c[1] < end]
    found = {tuple(x) for x in st["found"]}
    return path, side, calls, found, st["name"].get("custom-title") or st["name"].get("agent-name"), extra


def tier_of(claim_tier, meta):
    if claim_tier:
        return claim_tier
    at, desc = meta.get("agentType") or "?", meta.get("description") or ""
    m = re.fullmatch(r"worker-([a-z]+)(?:-([a-z]+))?", at)
    if m:
        return m[1] + ("/" + m[2] if m[2] else "")
    m = re.match(r"\s*\[([\w.-]+/[\w.-]+)\]", desc)
    return m[1] if m else at


def ledger_ids():
    """{(project, id without leading zeros): id as written} from the ledger, or None when it cannot be read."""
    try:
        con = sqlite3.connect(ledger_uri(), uri=True)
        try:
            return {(p, i.lstrip("0")): i for p, i in con.execute("select project, entry_id from entries")}
        finally:
            con.close()
    except sqlite3.Error as e:
        print(f"spend-report entries: ledger unreadable ({e}); description ids are not checked against it", file=sys.stderr)
        return None


def attribute(found, meta, parent_refs, known=None):
    """(project, id, tier, source) or None. A description's (project, id) must be a ledger entry when the ledger is known
    (a PR number reads like an id); a claim is a ledger write, so it is taken as is."""
    claims = {(p, i) for p, i, _ in found}
    if len(claims) == 1:
        p, i = next(iter(claims))
        return p, i, tier_of(next((t for _, _, t in found if t), None), meta), "claim"
    if claims:
        return None
    desc = meta.get("description") or ""
    ids = set(DESC.findall(desc))
    if len(ids) != 1:
        return None
    i = next(iter(ids))
    m = LEAD.match(desc)
    projects = {m[2]} if m and m[3] == i else {p for p, r in parent_refs if r.lstrip("0") == i.lstrip("0")}
    if not projects:   # the session's own ledger: the one project its todo.py calls name
        projects = {p for p, _ in parent_refs}
    if len(projects) != 1:
        return None
    p = next(iter(projects))
    if known is not None:
        i = known.get((p, i.lstrip("0")))
        if i is None:
            return None
    return p, i, tier_of(None, meta), "description"


def collect(start, end, cache=None):
    """Every transcript touched in the window: {main path: (name, $, references, extra)} and the workers with
    in-window spend as (path, parent path, meta, attribution or None, tokens, $, extra)."""
    files = sorted(p for p in glob.iglob(ROOT + "/**/*.jsonl", recursive=True) if os.path.getmtime(p) >= start - 3600)
    files += sorted({os.path.dirname(os.path.dirname(p)) + ".jsonl" for p in files if "/subagents/" in p} - set(files))
    files = [p for p in files if os.path.isfile(p)]
    with Pool(8) as pool:
        data = pool.map(partial(one, start=start, end=end, cache=cache), files, chunksize=4)
    seen, mains, workers = set(), {}, []
    for path, side, calls, found, name, extra in data:
        tok, usd = [0] * 5, 0.0
        for mid, t, i, cw, cw1, cr, out, model, sd, tools in calls:
            if mid in seen:   # a resumed or forked session repeats earlier calls
                continue
            seen.add(mid)
            usd += cost(model, i, cw, cw1, cr, out)
            for k, v in enumerate((i, cw - cw1, cw1, cr, out)):
                tok[k] += v
        if side:
            workers.append((path, found, tok, usd, extra))
        else:
            mains[path] = (name or os.path.basename(path)[:-6], usd, found, extra)
    known = ledger_ids()
    out = []
    for path, found, tok, usd, extra in workers:
        if not usd:
            continue
        try:
            with open(path[:-6] + ".meta.json") as f:
                meta = json.load(f)
        except (OSError, ValueError):
            meta = {}
        parent = os.path.dirname(os.path.dirname(path)) + ".jsonl"
        out.append((path, parent, meta, attribute(found, meta, mains.get(parent, (None, 0, set()))[2], known), tok, usd, extra))
    return mains, out


def build(start, end):
    mains, workers = collect(start, end)
    entries, unatt, split = {}, [0, 0.0], defaultdict(lambda: defaultdict(float))
    for path, parent, meta, a, tok, usd, extra in workers:
        if not a:
            unatt[0] += 1
            unatt[1] += usd
            continue
        e = entries.setdefault(a[:3], {"project": a[0], "entry": a[1], "tier": a[2], "workers": 0,
                                       "tokens": dict.fromkeys(("in", "cw5m", "cw1h", "cr", "out"), 0), "usd": 0.0, "source": a[3]})
        e["workers"] += 1
        e["usd"] += usd
        for k, v in zip(e["tokens"], tok):
            e["tokens"][k] += v
        if a[3] == "claim":   # one group can hold workers of both sources; a claim is the firmer one
            e["source"] = "claim"
        split[parent][a[:2]] += usd
    sup = []
    for path, (name, usd, _, _) in mains.items():
        w = split.get(path, {})
        tot = sum(w.values())
        if usd or w:
            sup.append({"session": name, "usd": round(usd, 4),
                        "split": [{"project": p, "entry": i, "usd": round(usd * v / tot, 4)} for (p, i), v in sorted(w.items())]})
    for e in entries.values():
        e["usd"] = round(e["usd"], 4)
    return {"schema": 1, "generated_at": iso(time.time()), "since": iso(start), "until": iso(end),
            "entries": sorted(entries.values(), key=lambda e: (e["project"], e["entry"], e["tier"])),
            "supervisor": sorted(sup, key=lambda s: -s["usd"]),
            "unattributed": {"workers": unatt[0], "usd": round(unatt[1], 4)}}


def main():
    ap = argparse.ArgumentParser(prog="spend-report.py entries")
    ap.add_argument("--since", type=when, required=True)
    ap.add_argument("--until", type=when, default=None)
    ap.add_argument("--json", action="store_true", required=True)
    # default: the file todo.py stats reads; KIT_STATE_DIR is set only inside the kit runner (an agent's shell lacks it)
    ap.add_argument("--out", help="default $KIT_STATE_DIR/spend/entries.json under the kit runner, else stdout; - for stdout")
    a = ap.parse_args()
    state = os.environ.get("KIT_STATE_DIR")
    out = a.out or (os.path.join(state, "spend", "entries.json") if state else "-")
    write(json.dumps(build(a.since, a.until or time.time()), indent=1) + "\n", out, ".entries-")


def write(text, out, prefix):
    """text to stdout (out "-") or atomically to the file out, its folder made."""
    if out == "-":
        sys.stdout.write(text)
        return
    d = os.path.dirname(os.path.abspath(out))
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=prefix)
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        os.replace(tmp, out)
    except BaseException:
        os.unlink(tmp)
        raise


if __name__ == "__main__":
    main()
