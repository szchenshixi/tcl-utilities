#!/usr/bin/env python3
import argparse
import csv
import math
from collections import defaultdict, Counter

def norm_name(s):
    if s is None:
        return ""
    s = str(s).strip()
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        s = s[1:-1]
    s = s.replace("\\[", "[").replace("\\]", "]").replace("\\/", "/")
    return s.strip()

def uniq_keep_order(seq):
    out = []
    seen = set()
    for x in seq:
        x = norm_name(x)
        if not x:
            continue
        if x not in seen:
            out.append(x)
            seen.add(x)
    return out

def read_index(path):
    data = {}
    with open(path, newline="") as f:
        for r in csv.DictReader(f):
            pid = norm_name(r["PathId"])
            data[pid] = {
                "PathId": pid,
                "StartPoint": norm_name(r.get("StartPoint", "")),
                "EndPoint": norm_name(r.get("EndPoint", "")),
                "Slack": r.get("Slack", ""),
                "TotalDelay": r.get("TotalDelay", ""),
                "NumHops": r.get("NumHops", ""),
            }
    return data

def read_hpins(path_info_csv):
    points = defaultdict(list)

    with open(path_info_csv, newline="") as f:
        for r in csv.DictReader(f):
            pid = norm_name(r["PathId"])
            try:
                idx = int(r["PointIndex"])
            except Exception:
                idx = 0
            typ = norm_name(r.get("Type", "")).lower()
            pname = norm_name(r.get("PointName", ""))
            points[pid].append((idx, typ, pname))

    hpins = {}
    for pid, arr in points.items():
        arr.sort(key=lambda x: x[0])
        seq = [pname for _, typ, pname in arr if typ == "hpin"]
        hpins[pid] = uniq_keep_order(seq)

    return hpins

def compute_idf(hpins_by_pid):
    n = len(hpins_by_pid)
    df = Counter()

    for _, hpins in hpins_by_pid.items():
        df.update(set(hpins))

    idf = {}
    for h, d in df.items():
        idf[h] = math.log((n + 1.0) / (d + 1.0)) + 1.0

    return idf

def select_base_anchors(hpins, idf, max_anchors):
    hpins = uniq_keep_order(hpins)
    n = len(hpins)

    if n <= max_anchors:
        return hpins

    if max_anchors <= 1:
        ranked = sorted(range(n), key=lambda i: -idf.get(hpins[i], 1.0))
        return [hpins[ranked[0]]]

    keep = {0, n - 1}

    if max_anchors >= 3:
        keep.add(n // 2)

    ranked = sorted(
        range(n),
        key=lambda i: (-idf.get(hpins[i], 1.0), abs(i - n / 2.0))
    )

    for i in ranked:
        keep.add(i)
        if len(keep) >= max_anchors:
            break

    return [hpins[i] for i in sorted(keep)]

def ordered_subset(full, selected):
    selected = set(selected)
    return [h for h in full if h in selected]

def add_unique_attempt(attempts, seen, anchors, level, start, end, min_resolved, reason):
    anchors = tuple(uniq_keep_order(anchors))
    if not anchors:
        return

    key = (anchors, bool(start), bool(end))
    if key in seen:
        return

    seen.add(key)
    attempts.append({
        "Level": level,
        "StartPoint": start,
        "EndPoint": end,
        "ThroughList": ";".join(anchors),
        "ThroughCount": len(anchors),
        "MinResolvedThrough": min(min_resolved, len(anchors)),
        "Reason": reason,
    })

def build_attempts(index_row, hpins, idf, max_anchors, max_attempts):
    start = index_row.get("StartPoint", "")
    end = index_row.get("EndPoint", "")

    hpins = uniq_keep_order(hpins)
    base = select_base_anchors(hpins, idf, max_anchors)

    attempts = []
    seen = set()

    if not base:
        return attempts

    # Level 0: endpoints + selected full anchor list
    add_unique_attempt(
        attempts, seen, base, 0, start, end,
        min_resolved=2 if len(base) >= 2 else 1,
        reason="base_selected_full"
    )

    # Level 1: drop-one fuzzy
    if len(base) >= 3:
        for i in range(len(base)):
            sub = base[:i] + base[i + 1:]
            add_unique_attempt(
                attempts, seen, sub, 1, start, end,
                min_resolved=2,
                reason=f"drop_one:{base[i]}"
            )

    # Level 2: spread triples / pairs
    if len(hpins) >= 3:
        spread = [hpins[0], hpins[len(hpins) // 2], hpins[-1]]
        add_unique_attempt(
            attempts, seen, spread, 2, start, end,
            min_resolved=2,
            reason="spread_triple"
        )

    # Sliding windows
    for win in [3, 2]:
        if len(hpins) >= win:
            for i in range(0, len(hpins) - win + 1):
                sub = hpins[i:i + win]
                add_unique_attempt(
                    attempts, seen, sub, 2, start, end,
                    min_resolved=2 if win >= 2 else 1,
                    reason=f"sliding_window_{win}"
                )

    # High-IDF rare anchors, kept in original order
    rare = sorted(hpins, key=lambda h: -idf.get(h, 1.0))
    for k in [3, 2]:
        if len(rare) >= k:
            sub = ordered_subset(hpins, rare[:k])
            add_unique_attempt(
                attempts, seen, sub, 2, start, end,
                min_resolved=2,
                reason=f"rare_{k}"
            )

    # Level 3: cone-only, no from/to
    for a in list(attempts):
        if a["ThroughCount"] >= 2:
            anchors = a["ThroughList"].split(";")
            add_unique_attempt(
                attempts, seen, anchors, 3, "", "",
                min_resolved=2,
                reason="cone_only:" + a["Reason"]
            )

    # Level 4: single rare anchor, only if endpoints are available
    if start or end:
        for h in rare[:min(3, len(rare))]:
            add_unique_attempt(
                attempts, seen, [h], 4, start, end,
                min_resolved=1,
                reason=f"single_rare:{h}"
            )

    attempts = sorted(attempts, key=lambda x: (x["Level"], -x["ThroughCount"]))

    return attempts[:max_attempts]

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--a-index", required=True, help="stage A path_index.csv")
    ap.add_argument("--a-info", required=True, help="stage A path_info.csv")
    ap.add_argument("--out", default="queries.csv")
    ap.add_argument("--max-anchors", type=int, default=6)
    ap.add_argument("--max-attempts", type=int, default=25)
    args = ap.parse_args()

    index = read_index(args.a_index)
    hpins_by_pid = read_hpins(args.a_info)
    idf = compute_idf(hpins_by_pid)

    fields = [
        "PathId",
        "AttemptId",
        "Level",
        "StartPoint",
        "EndPoint",
        "ThroughList",
        "ThroughCount",
        "MinResolvedThrough",
        "Reason",
    ]

    with open(args.out, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()

        for pid in sorted(index.keys()):
            hpins = hpins_by_pid.get(pid, [])
            attempts = build_attempts(
                index[pid],
                hpins,
                idf,
                args.max_anchors,
                args.max_attempts
            )

            for aid, a in enumerate(attempts):
                row = {
                    "PathId": pid,
                    "AttemptId": aid,
                    **a
                }
                w.writerow(row)

    print(f"[INFO] Wrote {args.out}")

if __name__ == "__main__":
    main()