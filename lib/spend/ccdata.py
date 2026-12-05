"""ccpool data for the spend scripts, from Prosper's ccpool folder: usage/usage-YYYY-MM-DD.jsonl, events/events-YYYY-MM-DD.jsonl
and state.json, in $PROSPER_CCPOOL_DIR, else ~/Library/Application Support/Prosper/agentpool (ccpool before
Prosper's rename). Rows come out in one flat
shape (account label, usage, limits). Reads only.
"""
import glob, json, os

_SUPPORT = os.path.expanduser("~/Library/Application Support/Prosper")
# Prosper's Agent Account Pool moved its folder from ccpool to agentpool (Prosper #2012); an older Prosper still has ccpool.
NEW = os.path.expanduser(os.environ.get("PROSPER_CCPOOL_DIR", "").strip()) or next(
    (d for d in (os.path.join(_SUPPORT, "agentpool"), os.path.join(_SUPPORT, "ccpool")) if os.path.isdir(d)),
    os.path.join(_SUPPORT, "agentpool"))


def seat_weights():
    """{account label: its fraction of a full-size account-week}, from the kit setting spend_small_accounts
    (KIT_SPEND_SMALL_ACCOUNTS): comma-separated entries, each `label` or `label=weight` (split on the last `=`). A bare
    label, or weight 0, is left out of the account-week fit and totals; a weight in (0, 1] scales the account's
    weekly-limit points to full-size points. An account not listed weighs 1. Exits with a message on a bad weight."""
    out = {}
    for e in os.environ.get("KIT_SPEND_SMALL_ACCOUNTS", "").split(","):
        label, eq, w = e.rpartition("=") if "=" in e else (e, "", "0")
        label = label.strip()
        try:
            v = float(w)
        except ValueError:
            v = None
        if eq and (not label or v is None or not 0 <= v <= 1):
            raise SystemExit(f"spend_small_accounts: {e.strip()!r} wants label=weight, the weight a number from 0 to 1 "
                             "(the account's fraction of a full-size week; 0 or a bare label leaves it out)")
        if label:
            out[label] = v
    return out


def labels():
    """Prosper keychain id -> account label."""
    names = {}
    try:
        acc = json.load(open(os.path.join(NEW, "state.json"))).get("accounts", {})
    except (OSError, ValueError):
        return names
    names.update({v.get("id"): k for k, v in acc.items() if isinstance(v, dict)})
    return names


def convert(r, names):
    """One Prosper usage row -> the flat shape (acct label, usage, limits)."""
    o = {"t": r.get("t"), "ms": r.get("ms"), "acct": names.get(r.get("acct"), r.get("acct")),
         "model": r.get("model"), "conv": f"{r['sess']}/{r.get('agent', '')}" if r.get("sess") else None}
    if "out" in r:
        cw5, cw1 = r.get("cw5") or 0, r.get("cw1") or 0
        o["usage"] = {"input_tokens": r.get("in") or 0, "output_tokens": r.get("out") or 0,
                      "cache_read_input_tokens": r.get("cr") or 0, "cache_creation_input_tokens": cw5 + cw1,
                      "cache_creation": {"ephemeral_5m_input_tokens": cw5, "ephemeral_1h_input_tokens": cw1}}
    o["limits"] = {k: {"utilization": v.get("u"), "reset": v.get("r")} for k, v in (r.get("lim") or {}).items()}
    o["mv"] = bool(r.get("mv"))
    o["st"], o["qc"], o["att"] = r.get("st"), bool(r.get("qc")), r.get("att") or 1
    return o


def usage_rows(since=None):
    """Every relayed response, oldest first; with since (YYYY-MM-DD) only the day files from that day on."""
    names = labels()
    for p in sorted(glob.glob(os.path.join(glob.escape(NEW), "usage", "usage-*.jsonl"))):
        if since and os.path.basename(p)[6:16] < since:
            continue
        for ln in open(p, errors="replace"):
            try:
                yield convert(json.loads(ln), names)
            except (ValueError, KeyError):
                continue


def bench_events():
    """(times of bench/rotate/retire/throttle-move events, times of all-benched rejections, times of refused startup quota checks,
    times of startup quota checks rescued by re-placement)."""
    ev, allb, qc, rescued = [], [], [], []
    # shortcut: Prosper's events file schema is not final; any event naming a rotation, retirement or move counts,
    # and moved conversations (mv) in the usage rows stand in until the events file exists.
    efiles = sorted(glob.glob(os.path.join(glob.escape(NEW), "events", "events-*.jsonl")))
    for p in efiles:
        for ln in open(p, errors="replace"):
            try:
                e = json.loads(ln)
            except ValueError:
                continue
            k = str(e.get("ev", "")).lower()
            if "all" in k and "bench" in k:
                allb.append(e["t"])
            elif any(s in k for s in ("rotat", "retire", "full", "move", "bench")):
                ev.append(e["t"])
    for o in usage_rows():
        if not efiles and o.get("mv"):
            ev.append(o["t"])
        if o.get("st") == 429:   # a 429 that reached the client
            # a refused quota check is Claude Code's startup probe; the conversation goes on under its own id
            (qc if o.get("qc") else allb).append(o["t"])
        elif o.get("qc") and o.get("att", 1) > 1:   # a quota check never retries, so att>1 is a re-placement
            rescued.append(o["t"])
    return sorted(ev), sorted(allb), sorted(qc), sorted(rescued)


def pins():
    """Live session pins: '<sid>/<agent>' -> account label, from Prosper's state."""
    try:
        return json.load(open(os.path.join(NEW, "state.json"))).get("pins", {})
    except (OSError, ValueError):
        return {}


if __name__ == "__main__":
    r = convert({"t": 1.0, "acct": "X", "sess": "s", "agent": "a", "in": 1, "out": 2, "cr": 3, "cw5": 4, "cw1": 5,
                 "lim": {"seven_day": {"u": 0.07, "r": 9, "s": "a"}}, "mv": True}, {"X": "acct-a"})
    assert r["acct"] == "acct-a" and r["conv"] == "s/a" and r["mv"] and r["st"] is None and not r["qc"] and r["att"] == 1
    assert r["usage"]["cache_creation_input_tokens"] == 9 and r["usage"]["cache_creation"]["ephemeral_1h_input_tokens"] == 5
    assert r["limits"]["seven_day"] == {"utilization": 0.07, "reset": 9}
    os.environ["KIT_SPEND_SMALL_ACCOUNTS"] = " acct-b , ,acct-c, *Team Seat = 0.154,acct-d=0,x=y=0.5"
    assert seat_weights() == {"acct-b": 0, "acct-c": 0, "*Team Seat": 0.154, "acct-d": 0, "x=y": 0.5}, seat_weights()
    for bad in ("a=big", "a=1.5", "a=-0.1", "=0.5", "a=nan", "a="):
        os.environ["KIT_SPEND_SMALL_ACCOUNTS"] = bad
        try:
            seat_weights()
            raise AssertionError(f"accepted {bad!r}")
        except SystemExit as x:
            assert "label=weight" in str(x), x
    del os.environ["KIT_SPEND_SMALL_ACCOUNTS"]
    assert seat_weights() == {}
    print("ccdata: checks passed")
