"""Weekly-limit points used per account per local day (--hourly: per hour), measured from the ccpool usage rows (ccdata.py).
Running max of seven_day utilization per reset window; 100 points = one account-week of that account. The full-size
total weighs each account by its seat size (ccdata.seat_weights: 100 weighted points = one full-size account-week)."""
import sys
from collections import defaultdict
from datetime import datetime
from ccdata import NEW, usage_rows, seat_weights


def readings(rows=None):
    """{account: [(time, seven_day utilization or None, reset, row)]}, oldest first; rows default to every usage row."""
    obs = defaultdict(list)
    for o in usage_rows() if rows is None else rows:
        s = (o.get("limits") or {}).get("seven_day") or {}
        try: u = float(s["utilization"])
        except (KeyError, TypeError, ValueError): u = None
        if o.get("acct") is None or o.get("t") is None: continue
        obs[o["acct"]].append((o["t"] - (o.get("ms") or 0) / 1000, u, s.get("reset"), o))
    for rs in obs.values():
        rs.sort(key=lambda x: (x[0], -1 if x[1] is None else x[1]))
    return obs


def rises(rs):
    """(time, points, row, first) per row of one account: points = the rise of the running max of utilization in its
    reset window (0 when it did not rise, None for a row without a reading or the first reading of a window, which
    sets first)."""
    win = top = None
    for t, u, r, o in rs:
        if u is None:
            yield t, None, o, False
        elif r != win:
            win, top = r, u
            yield t, None, o, True
        elif u > top + 1e-9:
            yield t, (u - top) * 100, o, False
            top = u
        else:
            yield t, 0.0, o, False


def main():
    fmt = "%m-%d %a %H" if sys.argv[1:] == ["--hourly"] else "%Y-%m-%d %a"
    seat = seat_weights()   # a smaller plan counts its fraction of a full-size week; 0 leaves it out
    obs = {a: [x for x in rs if x[1] is not None] for a, rs in readings().items()}
    obs = {a: rs for a, rs in obs.items() if rs}
    if not obs:
        sys.exit(f"spend-report points: no ccpool usage rows in {NEW}")
    day = defaultdict(lambda: defaultdict(float))
    first = min(min(x[0] for x in v) for v in obs.values())
    for a, rs in obs.items():
        for t, p, _, _ in rises(rs):
            if p:
                day[datetime.fromtimestamp(t).strftime(fmt)][a] += p
    print("data since", datetime.fromtimestamp(first))
    accts = sorted(obs)
    print("day            " + " ".join(f"{a[:10]:>10s}" for a in accts) + "  full-size total")
    for d in sorted(day):
        tot = sum(v * seat.get(a, 1) for a, v in day[d].items())
        print(f"{d}  " + " ".join(f"{day[d].get(a,0):10.0f}" for a in accts) + f"  {tot:6.0f}")


if __name__ == "__main__":
    main()
