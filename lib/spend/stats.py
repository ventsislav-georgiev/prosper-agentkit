"""Stats for the stats modal as JSON (schema 2): totals, each group, each session. See spend-report.py's usage.

A session is every main transcript of that name (custom title, else agent name, else file id) and its workers
(entries.py ties them to entries and tiers). Points: each account's measured weekly-utilization rise (points.py) is
split over the usage rows since its reading last rose, weighted by list-price dollars; a row belongs to the session
whose transcript id is its `sess`, else to "unattributed". Accounts show by label only. Groups come from the caller.

Per group, next to `totals` (over the chosen window): `week_points` (the group's points inside each account's CURRENT
reset week only, so its share of the week never passes 100% on a long window); `qa_spend` (dollars, main + workers, of
the members whose name ends in `-qa`); `qa_share` (qa_spend / the group's spend, 0..1); `defects` {count, fail_reviews,
qa_findings} in the window, by the members' ledger projects (each member's `ledger_project`): a review event with
verdict fail on an entry of those projects, by any actor, counts 1; a round appended on a `-qa` member's project by any
actor not starting with `worker-` (workers report fixes), or on any member's project by an actor ending in `-qa`,
counts its finding lines (a line whose first word, after
leading spaces and marks like "-", "*" or "**", is n<N> or f<N> in either case; INFO lines are no defect and h<N> holds
already arrive as fail reviews); `count` = fail_reviews + qa_findings; `defects_per_100_usd_qa` (null when qa_spend is
0). A project two groups reach counts in each; `totals.defects` at the top counts each event once over every session's
project. Schema 2 keeps every schema 1
field.
"""
import argparse, json, math, os, re, sqlite3, sys, time
from collections import defaultdict
from datetime import datetime, timezone

from ccdata import labels, small_accounts, usage_rows
from entries import collect, iso, tier_of, when, write
from points import readings, rises
from report import cost, ledger_uri

PR = re.compile(r"https?://[^\s/]+/[^\s/]+/[^\s/]+/(?:pull|-/merge_requests)/\d+")   # todo.py's PR pattern


def weight(o):
    u = o.get("usage") or {}
    return cost(o.get("model") or "", u.get("input_tokens") or 0, u.get("cache_creation_input_tokens") or 0,
                (u.get("cache_creation") or {}).get("ephemeral_1h_input_tokens") or 0,
                u.get("cache_read_input_tokens") or 0, u.get("output_tokens") or 0)


def split(obs, owner, start, end):
    """In-window rises split over the rows since the previous rise: ({name: [(account, time, points)]}, unattributed)."""
    got, un = defaultdict(list), 0.0
    for acct, rs in obs.items():
        pend = defaultdict(float)
        for t, pts, o, first in rises(rs):
            if first:   # a reset window's first reading is its baseline: rows before it are never measured
                pend.clear()
                continue
            pend[(o.get("conv") or "").split("/")[0]] += weight(o)
            if pts and start <= t < end:
                w = sum(pend.values())
                un += 0 if w > 0 else pts
                for s, x in pend.items() if w > 0 else ():
                    if s in owner:
                        got[owner[s]].append((acct, t, pts * x / w))
                    else:
                        un += pts * x / w
            if pts:
                pend.clear()
    return got, un


def ledger(start, end):
    """{project: {paths, alias_of, closed: {entry: PR urls}, reviews: [(tier, verdict)]}}, read-only; {} if unreadable."""
    s, e = (datetime.fromtimestamp(x, timezone.utc).isoformat(timespec="seconds") for x in (start, end))
    out, done, prs = {}, set(), defaultdict(list)
    try:
        con = sqlite3.connect(ledger_uri(), uri=True)
        try:
            for name, alias, paths in con.execute("select name, alias_of, paths from projects"):
                out[name] = {"paths": [p.strip() for p in (paths or "").splitlines() if p.strip()], "alias_of": alias,
                             "closed": {}, "reviews": []}
            for p, i, action, payload, at in con.execute("select project, entry_id, action, payload, occurred_at from events "
                                                         "where action in ('status','append:review') order by id"):
                try:
                    pl = json.loads(payload)
                except ValueError:
                    continue
                if action == "append:review":
                    if s <= at < e and pl.get("verdict") in ("pass", "fail") and p in out:
                        out[p]["reviews"].append((pl.get("tier") or "?", pl["verdict"]))
                    continue
                prs[(p, i)] += pl.get("prs") or PR.findall(pl.get("note") or "")
                if s <= at < e and pl.get("status") == "DONE":
                    done.add((p, i))
        finally:
            con.close()
    except sqlite3.Error as err:
        print(f"spend-report stats: ledger unreadable ({err}); output counts are null", file=sys.stderr)
    for p, i in done:
        if p in out:
            out[p]["closed"][i] = set(prs[(p, i)])
    return out


FINDING = re.compile(r"^[^\w\n]*[nNfF]\d+\b", re.M)   # shortcut: the QA finding-line marks as written today


def defect_events(start, end):
    """[(event id, project, 'fail_review' | 'qa_finding', defects, actor ends in -qa)] in the window, read-only: a fail
    review is 1 defect, a round its finding lines (a round without one, or by a worker-* actor, is left out); [] if the ledger is unreadable."""
    s, e = (datetime.fromtimestamp(x, timezone.utc).isoformat(timespec="seconds") for x in (start, end))
    out = []
    try:
        con = sqlite3.connect(ledger_uri(), uri=True)
        try:
            for n, p, who, action, payload in con.execute("select id, project, actor, action, payload from events where occurred_at >= ? "
                                                    "and occurred_at < ? and action in ('append:review','append:round')", (s, e)):
                try:
                    pl = json.loads(payload)
                except ValueError:
                    continue
                k = len(FINDING.findall(pl.get("text") or "")) if action == "append:round" else 0
                if action == "append:review" and pl.get("verdict") == "fail":
                    out.append((n, p, "fail_review", 1, False))
                elif k and not (who or "").startswith("worker-"):   # workers report fixes, never findings
                    out.append((n, p, "qa_finding", k, (who or "").endswith("-qa")))
        finally:
            con.close()
    except sqlite3.Error:
        pass   # ledger() already said so
    return out


def project_of(name, cwd, led):
    """The project named as the session, else the one whose paths claim the longest part of its start folder."""
    p = name if name in led else max((p for p, v in led.items() if cwd and any(x in cwd for x in v["paths"])),
                                     key=lambda p: max(len(x) for x in led[p]["paths"] if x in cwd), default=None)
    return (led[p]["alias_of"] or p) if p else None


def tiers(rows):
    out = defaultdict(lambda: {"count": 0, "usd": 0.0, "reviews": {"pass": 0, "fail": 0}})
    for tier, n, usd, verdicts in rows:
        out[tier]["count"] += n
        out[tier]["usd"] += usd
        for v in verdicts:
            out[tier]["reviews"][v] += verdicts[v]
    return [{"tier": k, **v} for k, v in sorted(out.items())]


def session(name, paths, mains, workers, pts, led, lab):
    """One session's facts before summing: points as (label, time, points), PR urls as a set, compaction gaps as a list."""
    mine = [w for w in workers if w[1] in paths]
    cwd = next((mains[p][3]["cwd"] for p in paths if mains[p][3]["cwd"]), None)
    proj = project_of(name, cwd, led) if paths else None
    p = led.get(proj, {"closed": {}, "reviews": []})
    return {"name": name, "found": bool(paths), "ledger_project": proj, "points": [(lab(a), t, x) for a, t, x in pts],
            "spend_usd": {"main": sum(mains[q][1] for q in paths), "workers": sum(w[5] for w in mine)},
            "output": {"entries_closed": {(proj, i) for i in p["closed"]}, "prs_merged": {u for v in p["closed"].values() for u in v}} if proj else None,
            "workers": [(a[2] if a else tier_of(None, meta), 1, usd, {}) for _, _, meta, a, _, usd, _ in mine]
            + [(t, 0, 0.0, {v: 1}) for t, v in p["reviews"]],
            "waste": {"compactions": [g for q in paths for g in mains[q][3]["compactions"]],
                      "cache_expiry_rewrites_usd": sum(mains[q][3]["expiry_usd"] for q in paths),
                      "workers_over_200k": sum(1 for w in mine if w[6]["peak"] >= 200000),   # report.py's >=200k
                      "ack_messages": sum(mains[q][3]["acks"] for q in paths)}}


def total(ss):
    """session() rows summed into the output shape. A PR url counts once; a session without a ledger project adds
    nothing to output, which is null when none has one."""
    day, hour, acct = defaultdict(float), defaultdict(float), defaultdict(float)
    pts = [x for s in ss for x in s["points"]]
    for a, t, p in pts:
        d = datetime.fromtimestamp(t)
        day[d.strftime("%Y-%m-%d")] += p
        hour[d.strftime("%Y-%m-%d %H:00")] += p
        acct[a] += p
    out = [s["output"] for s in ss if s["output"]]
    pts_total = sum(p for _, _, p in pts)
    closed = len(set().union(*(o["entries_closed"] for o in out)))   # two sessions of one project: each entry once
    g = sorted(x for s in ss for x in s["waste"]["compactions"])
    q = lambda f: round(g[min(len(g) - 1, int(len(g) * f))], 1) if g else None
    return {"points": {"total": pts_total, "by_day": [{"day": k, "points": v} for k, v in sorted(day.items())],
                       "by_hour": [{"hour": k, "points": v} for k, v in sorted(hour.items())], "by_account": dict(sorted(acct.items()))},
            "spend_usd": {k: sum(s["spend_usd"][k] for s in ss) for k in ("main", "workers")},
            "output": {"entries_closed": closed, "prs_merged": len(set().union(*(o["prs_merged"] for o in out))),
                       "points_per_closed_entry": pts_total / closed if closed else None} if out else
                      dict.fromkeys(("entries_closed", "prs_merged", "points_per_closed_entry")),
            "workers": tiers(w for s in ss for w in s["workers"]),
            "waste": {"compactions": {"count": len(g), "median_s": q(0.5), "p90_s": q(0.9)},
                      **{k: sum(s["waste"][k] for s in ss) for k in ("cache_expiry_rewrites_usd", "workers_over_200k", "ack_messages")}}}


def capacity(obs, end, lab, small):
    """Accounts with a reading (a smaller plan's left out of account_weeks and week_points_used) and their resets."""
    weeks, used, resets = 0, 0.0, []
    for a, rs in sorted(obs.items(), key=lambda x: lab(x[0])):
        last = next((x for x in reversed(rs) if x[1] is not None and x[0] < end), None)
        if not last:
            continue
        r = last[2] if isinstance(last[2], (int, float)) else None
        if lab(a) not in small:
            weeks += 1
            used += last[1] * 100 if r is None or r > end else 0   # a passed reset leaves nothing used this week
        resets.append({"label": lab(a), "at": iso(r) if r else None})
    return {"account_weeks": weeks, "week_points_used": used, "resets": resets}


def week_starts(obs, end):
    """{account: start of its current reset week}: a week before the reset still ahead, else the reset that passed."""
    out = {}
    for a, rs in obs.items():
        last = next((x for x in reversed(rs) if x[1] is not None and x[0] < end), None)
        r = last[2] if last and isinstance(last[2], (int, float)) else None
        out[a] = (r - 7 * 86400 if r > end else r) if r else end - 7 * 86400
    return out


def defect_count(projects, qa_projects, events):
    """{count, fail_reviews, qa_findings} of the events on those projects, each event once: a fail review, and a finding
    round on one of qa_projects (the -qa members' projects) or by a -qa actor."""
    d = {"count": 0, "fail_reviews": 0, "qa_findings": 0}
    for p, kind, k, qa_actor in {e[0]: e[1:] for e in events}.values():
        if p in projects and (kind == "fail_review" or p in qa_projects or qa_actor):
            d["fail_reviews" if kind == "fail_review" else "qa_findings"] += k
            d["count"] += k
    return d


def qa_return(ms, r, week, defects):
    """A group's QA numbers from its members' session() rows, its in-week points and the window's defect events
    (attributed by the members' ledger projects; a member with none adds nothing)."""
    usd = lambda x: r[x]["spend_usd"]["main"] + r[x]["spend_usd"]["workers"]
    qa, spend = [x for x in ms if x.endswith("-qa")], sum(usd(x) for x in ms)
    qa_usd = sum(usd(x) for x in qa)
    d = defect_count({r[x]["ledger_project"] for x in ms} - {None}, {r[x]["ledger_project"] for x in qa} - {None}, defects)
    return {"week_points": sum(p for x in ms for _, _, p in week.get(x, [])), "qa_spend": qa_usd,
            "qa_share": qa_usd / spend if spend else 0.0, "defects": d,
            "defects_per_100_usd_qa": d["count"] * 100 / qa_usd if qa_usd else None}


def stats(groups, start, end, mains, workers, rows, led, known, small, defects=()):
    """The document from entries.collect's transcripts, converted usage rows, ledger() and the known account labels;
    groups = [(name, [member names])]."""
    obs = readings(rows)
    n = iter(range(1, 1 << 30))
    hidden = defaultdict(lambda: f"unlabeled-{next(n)}")   # an account without a label never shows its id
    lab = lambda a: a if a in known else hidden[a]
    owner = {os.path.basename(p)[:-6]: m[0] for p, m in mains.items()}
    got, un = split(obs, owner, start, end)
    ws = week_starts(obs, end)
    week = {x: [(a, t, p) for a, t, p in v if t >= ws.get(a, 0)] for x, v in split(obs, owner, min([start, *ws.values()]), end)[0].items()}
    paths = defaultdict(list)
    for p, m in sorted(mains.items()):
        paths[m[0]].append(p)
    active = {m[0] for m in mains.values() if m[1]} | {mains[w[1]][0] for w in workers if w[1] in mains} | set(got)
    groups = [(g, list(dict.fromkeys(ms))) for g, ms in groups]
    grouped = {x for _, ms in groups for x in ms}
    r = {x: session(x, paths.get(x, []), mains, workers, got.get(x, []), led, lab) for x in sorted(active) + sorted(grouped - active)}
    defects = [(n, (led.get(p) or {}).get("alias_of") or p, *e) for n, p, *e in defects]   # an alias's events count for its project
    proj = lambda xs: {r[x]["ledger_project"] for x in xs} - {None}
    return rounded({"schema": 2, "window": {"since": iso(start), "until": iso(end)},
                    "totals": {**total([r[x] for x in sorted(active)]),
                               "defects": defect_count(proj(r), proj(x for x in r if x.endswith("-qa")), defects)},
                    "groups": [{"name": g, "members": ms, "totals": total([r[x] for x in ms]),
                                **qa_return(ms, r, week, defects)} for g, ms in groups],
                    "sessions": {x: {**{k: r[x][k] for k in ("name", "found", "ledger_project")}, **total([r[x]])} for x in r},
                    "ungrouped": sorted(active - grouped), "unattributed": {"points": un},
                    "capacity": capacity(obs, end, lab, small)})


def rounded(x):
    if isinstance(x, float):
        return round(x, 4) if math.isfinite(x) else None
    if isinstance(x, dict):
        return {k: rounded(v) for k, v in x.items()}
    return [rounded(v) for v in x] if isinstance(x, list) else x


def selftest():
    T = 1e9
    row = lambda t, a, ss, u: {"t": T + t, "acct": a, "conv": ss + "/", "usage": {"output_tokens": 1000},
                               "limits": {"seven_day": {"utilization": u, "reset": T + 1e5}}}
    rows = [row(0, "acct-a", "sa", .1), row(1, "acct-a", "sa", .1), row(2, "acct-a", "sb", .12), row(3, "acct-a", "zz", .13),
            row(4, "key-9", "sd", .5), row(5, "key-9", "sd", .51)]   # 2 points over sa, sb; 1 unowned; 1 to d
    x = {"cwd": None, "compactions": [], "expiry_usd": 0.0, "peak": 0, "acks": 0}
    mains = {f"/p/s{n}.jsonl": (n, 1.0, set(), x) for n in "abcd"}
    d = stats([("g1", ["a", "b"]), ("g2", ["b", "c", "nobody"])], T, T + 9, mains, [], rows, {}, {"acct-a"}, set())
    s, g, pt = d["sessions"], d["groups"], lambda n: s[n]["points"]["total"]
    assert (pt("a"), pt("b"), pt("d"), d["unattributed"]["points"], d["totals"]["points"]["total"]) == (1, 1, 1, 1, 3), d
    assert [x["totals"]["points"]["total"] for x in g] == [2, 1] and d["totals"]["spend_usd"]["main"] == 4   # b once
    assert d["ungrouped"] == ["d"] and not s["nobody"]["found"] and s["nobody"]["output"]["entries_closed"] is None
    assert not re.search(r"@|key-9", json.dumps(d)) and "unlabeled-1" in s["d"]["points"]["by_account"], "labels only"
    o = lambda *ids: {"name": "", "points": [], "spend_usd": {"main": 0, "workers": 0}, "workers": [],
                      "waste": {"compactions": [], "cache_expiry_rewrites_usd": 0, "workers_over_200k": 0, "ack_messages": 0},
                      "output": {"entries_closed": {("p", i) for i in ids}, "prs_merged": set()}}
    assert total([o("1", "2"), o("2", "3")])["output"]["entries_closed"] == 3, "an entry counts once across sessions"
    # QA return and week_points: a 30-day window holds an older reset week (3 points to a) and the current one (2 to a-qa, 1 to b)
    E, D = 20 * 86400.0, 86400.0
    wk = lambda t, u, ss, reset: {"t": E + t * D, "acct": "acct-a", "conv": ss + "/", "usage": {"output_tokens": 1000},
                                 "limits": {"seven_day": {"utilization": u, "reset": E + reset * D}}}
    rows = [wk(-10, .10, "sa", -5), wk(-9, .13, "sa", -5), wk(-3, .02, "sq", 2), wk(-2, .04, "sq", 2), wk(-1, .05, "sb", 2)]
    # defects go by the members' ledger projects (found from the start folder), not by who wrote the event
    mains = {f"/p/{n}.jsonl": (m, 1.0, set(), {**x, "cwd": c}) for n, m, c in
             (("sa", "a", "/w/pj"), ("sq", "a-qa", "/w/pj/sub"), ("sb", "b", "/w/ot"))}
    led = {p: {"paths": ps, "alias_of": al, "closed": {}, "reviews": []}
           for p, ps, al in (("pj", ["/w/pj"], None), ("ot", ["/w/ot"], None), ("al", [], "pj"), ("far", ["/w/far"], None))}
    # (id, project, kind, defects, actor ends in -qa): pj is a-qa's project, so its rounds count whoever wrote them; on ot
    # (no -qa member) only a -qa actor's round counts; far is no member's project; event 6 is read twice and counts once
    ev = [(1, "pj", "fail_review", 1, False), (2, "pj", "qa_finding", 1, False), (3, "al", "qa_finding", 3, False),
          (4, "ot", "fail_review", 1, False), (5, "far", "fail_review", 1, False), (6, "ot", "qa_finding", 2, True),
          (6, "ot", "qa_finding", 2, True), (7, "ot", "qa_finding", 1, False), (8, "far", "qa_finding", 1, True)]
    gs = [("g", ["a", "a-qa"]), ("h", ["b"]), ("nobody", ["zz"]), ("both", ["a", "b"])]
    doc = stats(gs, E - 30 * D, E, mains, [], rows, led, {"acct-a"}, set(), ev)
    wide = doc["groups"]
    narrow = stats(gs, E - 7 * D, E, mains, [], rows, led, {"acct-a"}, set(), ev)["groups"]
    assert [(x["totals"]["points"]["total"], x["week_points"]) for x in wide] == [(5, 2), (1, 1), (0, 0), (4, 1)], wide
    assert [(x["totals"]["points"]["total"], x["week_points"]) for x in narrow] == [(2, 2), (1, 1), (0, 0), (1, 1)], narrow
    g, h, z, both = wide
    assert both["defects"] == {"count": 4, "fail_reviews": 2, "qa_findings": 2}, "no -qa member: only a -qa actor's round"
    assert doc["totals"]["defects"] == {"count": 8, "fail_reviews": 2, "qa_findings": 6}, "a shared project: once overall"
    assert (g["qa_spend"], g["qa_share"], g["defects"], g["defects_per_100_usd_qa"]) == (
        1.0, .5, {"count": 5, "fail_reviews": 1, "qa_findings": 4}, 500.0), g
    assert (h["qa_spend"], h["qa_share"], h["defects"], h["defects_per_100_usd_qa"]) == (
        0, 0.0, {"count": 3, "fail_reviews": 1, "qa_findings": 2}, None), "no -qa member: no QA spend, so no rate"
    # finding lines: n<N> / f<N> first word in either case after marks; not INFO, not h<N> holds, not a later word
    text = "pass 1\nn1 a\n - F2: b\n**f3** c\n\tN4 d\nINFO: e\nh1 hold\nnote n5\nf2x\n* \nn"
    assert len(FINDING.findall(text)) == 4, FINDING.findall(text)
    assert (z["qa_share"], z["qa_spend"], z["defects"]["count"]) == (0.0, 0, 0), "no ledger project: no share, no defects"
    print("stats: checks passed")


def main():
    if sys.argv[1:] == ["--selftest"]:
        return selftest()
    ap = argparse.ArgumentParser(prog="spend-report.py stats")
    ap.add_argument("--group", action="append", default=[], metavar="NAME=a,b", help="a group and its members (repeatable)")
    ap.add_argument("--sessions", help="a,b: one unnamed group")
    ap.add_argument("--since", type=when, default=None, help="default 7d")
    ap.add_argument("--until", type=when, default=None)
    ap.add_argument("--json", action="store_true", required=True)
    ap.add_argument("--out", default="-", help="a file written atomically, or - (default) for stdout")
    a = ap.parse_args()
    groups = []
    for g in a.group + ([None] if a.sessions is not None else []):
        name, _, ms = ("", "=", a.sessions) if g is None else g.partition("=")
        if g is not None and (not _ or not name.strip()):
            ap.error(f"--group wants NAME=a,b: {g}")
        groups.append((name.strip() if g is not None else None, [m.strip() for m in ms.split(",") if m.strip()]))
    end = a.until or time.time()
    start = a.since if a.since is not None else end - 7 * 86400
    # under the kit runner the transcript facts read so far are kept, so a modal opening re-reads only appended lines
    state = os.environ.get("KIT_STATE_DIR")
    mains, workers = collect(start, end, os.path.join(state, "spend", "scan-cache") if state else None)
    # a reset window holding the start opened at most a week before it; a day of slack for the file date's zone
    rows = list(usage_rows(datetime.fromtimestamp(start - 8 * 86400).strftime("%Y-%m-%d")))
    doc = stats(groups, start, end, mains, workers, rows, ledger(start, end), set(labels().values()), small_accounts(),
                defect_events(start, end))
    write(json.dumps(doc, indent=1) + "\n", a.out, ".stats-")


if __name__ == "__main__":
    main()
