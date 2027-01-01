#!/usr/bin/env python3
"""Collects every number of the README from the result files into results/facts.json, and writes the README's results table.

Usage: python facts.py [trial]. facts_test.py recalculates the numbers from the raw answers.
The rules are in PLAN.md: the median of the valid runs with the lowest and highest. Nothing failed while the node was off
counts as 0 s, and a run that did not recover counts as longer than any time. Only rounds that finished in both setups count.
"""
import json
import re
import statistics
import sys
from pathlib import Path

PREFIX = sys.argv[1] if len(sys.argv) > 1 else "phase4"
RESULTS = Path(__file__).parent / "results"
README = Path(__file__).parent / "README.md"
TESTS = {
    "none": "No failure",
    "app-crash": "App process killed",
    "db-crash": "Main database process killed",
    "app-node": "Machine with the only app copy of basic off",
    "db-node": "Machine with the main database off",
}
NEVER = float("inf")


def value(text, name):
    found = re.findall(rf"^{re.escape(name)}: (.*)$", text, re.M)
    return found[-1] if found else None


def number(text, name):
    found = value(text, name)
    return int(re.match(r"\d+", found)[0]) if found else None


def confirmed_at(rows):
    """When each confirmed booking reached a user, in ms since 1970."""
    return sorted(int(row[2]) + float(row[4]) * 1000 for row in rows if row[3] == "201")


def read_run(path, round_number=None):
    text = path.read_text(encoding="utf-8")
    _, setup, test = re.fullmatch(r"(\w+)-(basic|hardened)-(.+)-\d+", path.stem).groups()
    run = {
        "file": f"results/{path.name}",
        "round": round_number,
        "setup": setup,
        "test": test,
        "valid": value(text, "RESULT") == "valid",
        "why_bad": re.findall(r"^BAD RUN: (.*)$", text, re.M),
        "commit": value(text, "Commit"),
        "started": value(text, "Started"),
    }
    recovery = value(text, "recovery time")
    if recovery is None:  # it stopped before any booking
        return run
    seconds = re.match(r"([\d.]+) s", recovery)
    later = re.search(r"but (\d+) more seats failed later", recovery)
    rows = [line.split("\t") for line in path.with_suffix(".tsv").read_text(encoding="utf-8").splitlines()]
    good = lambda row: row[3] in ("201", "409") and float(row[4]) <= 10
    run |= {
        "requests": number(text, "requests by A and B"),
        "failed": number(text, "failed requests"),
        "recovery_s": float(seconds[1]) if seconds else NEVER if recovery.startswith("NOT RECOVERED") else 0.0,
        "seats_failed_after_recovery": int(later[1]) if later else 0,
        "seats_not_sold_right": number(text, "seats not sold right the first time"),
        "slow_answers": sum(row[0] != "C" and good(row) and float(row[4]) > 2 for row in rows),
        "longest_failed_wait_s": round(max((float(row[4]) for row in rows if row[0] != "C" and not good(row)), default=0), 1),
        "longest_gap_s": round(max(b - a for a, b in zip(confirmed_at(rows), confirmed_at(rows)[1:])) / 1000, 1),  # without a confirmed booking
        "confirmed": sum(row[3] == "201" for row in rows),
        "lost": number(text, "lost bookings"),
        "double": number(text, "double bookings"),
        "unknown": number(text, "unknown bookings"),
        "unknown_saved": int(re.search(r"of which saved: (\d+)", text)[1]),
    }
    return run


def log_time(text, words):
    """Seconds since midnight of the first log line with these words, or None."""
    found = re.search(rf"^(\d\d):(\d\d):([\d.]+) .*{words}", text, re.M)
    return int(found[1]) * 3600 + int(found[2]) * 60 + float(found[3]) if found else None


def read_log(run):
    """What the saved logs of a hardened node test say about the main database, in seconds."""
    text = (RESULTS / run["file"].split("/")[1].replace(f"{PREFIX}-", f"{PREFIX}-logs-")).read_text(encoding="utf-8")
    asked = re.search(r"^(\d\d):(\d\d):(\d\d)Z power off of", (RESULTS / run["file"].split("/")[1]).read_text(encoding="utf-8"), re.M)
    off = int(asked[1]) * 3600 + int(asked[2]) * 60 + int(asked[3])
    ready = log_time(text, "database system is ready to accept connections")
    if run["test"] == "app-node":
        down = log_time(text, "Primary should step down")
        return {"file": run["file"], "main_database_down_s": round(ready - down) if down else 0}
    failover, promote = log_time(text, "initiating a failover"), log_time(text, "received promote request")
    rows = [line.split("\t") for line in (RESULTS.parent / run["file"]).with_suffix(".tsv").read_text(encoding="utf-8").splitlines()]
    first = next(time for time in confirmed_at(rows) if time / 1000 % 86400 > ready)
    return {
        "file": run["file"],
        "until_failover_s": round(failover - off),
        "until_promotion_s": round(promote - failover),
        "promotion_s": round(ready - promote),
        "until_first_booking_s": round(first / 1000 % 86400 - ready),
    }


def back_after_power_on(run):
    """Basic without its database node: seconds from the power on to the first confirmed booking."""
    path = RESULTS.parent / run["file"]
    on = int(re.search(r"off_until=(\d+)", path.read_text(encoding="utf-8"))[1])
    rows = [line.split("\t") for line in path.with_suffix(".tsv").read_text(encoding="utf-8").splitlines()]
    return {"file": run["file"], "seconds": round((next(time for time in confirmed_at(rows) if time > on) - on) / 1000)}


def spread(values):
    values = sorted(values)
    return {"median": statistics.median_high(values) if NEVER in values else round(statistics.median(values), 2), "low": values[0], "high": values[-1]}


def plain(data):
    """JSON has no infinity."""
    if isinstance(data, dict):
        return {key: plain(item) for key, item in data.items()}
    if isinstance(data, list):
        return [plain(item) for item in data]
    return "not back" if data == NEVER else data


def cell(numbers, unit=""):
    show = lambda n: "not back" if n == "not back" else f"{n:.1f}{unit}" if unit else f"{n:g}"
    if numbers["low"] == numbers["high"]:
        return show(numbers["median"])
    return f"{show(numbers['median'])} ({show(numbers['low'])} to {show(numbers['high'])})"


def table(facts):
    lines = ["| Test | Basic: failed requests | Basic: recovery | Hardened: failed requests | Hardened: recovery |", "|---|---|---|---|---|"]
    for test, title in TESTS.items():
        if test not in facts["table"]:
            continue
        cells = [title]
        for setup in ("basic", "hardened"):
            row = facts["table"][test].get(setup)
            if not row:
                cells += ["no valid run"] * 2
                continue
            fewer = f", {row['valid_runs']} valid run{'s' * (row['valid_runs'] > 1)}" if row["valid_runs"] < facts["rounds_finished"] else ""
            if row["failed"]["high"] == 0:
                recovery = "nothing failed"
            elif row["recovery_s"]["high"] == 0:
                recovery = "0 s while the node was off"
            else:
                recovery = cell(row["recovery_s"], " s")
            if row["runs_that_failed_again"]:
                recovery += f", more seats failed later in {row['runs_that_failed_again']} of {row['valid_runs']} runs"
            cells += [cell(row["failed"]) + fewer, recovery]
        lines.append("| " + " | ".join(cells) + " |")
    return "\n".join(lines)


def constant(file, pattern):
    return int(re.search(pattern, (Path(__file__).parent / file).read_text(encoding="utf-8"), re.M)[1])


def main():
    rounds = (RESULTS / f"{PREFIX}-rounds.txt").read_text(encoding="utf-8")
    runs = [read_run(RESULTS / Path(file).name, int(n)) for n, file in re.findall(r"^round (\d+): (\S+) ", rounds, re.M)]
    commits = {run["commit"] for run in runs}
    assert len(commits) == 1, f"the runs come from more than one commit: {commits}"
    wanted = {(setup, test) for setup in ("basic", "hardened") for test in (("none", "db-node") if PREFIX == "trial" else TESTS)}
    finished = [n for n in {run["round"] for run in runs} if {(run["setup"], run["test"]) for run in runs if run["round"] == n} == wanted]
    for run in runs:
        run["counted"] = run["valid"] and run["round"] in finished
    valid = [run for run in runs if run["counted"]]
    total = lambda some, name: sum(run.get(name, 0) for run in some)
    counts = ("confirmed", "lost", "double", "unknown", "unknown_saved")
    cost = (RESULTS / "cost.txt").read_text(encoding="utf-8")
    sessions = [
        {"created": c, "deleted": d, "hours": float(h), "usd": float(u)}
        for c, d, h, u in re.findall(r"^(\S+Z) (\S+Z) +([\d.]+) +([\d.]+)$", cost, re.M)
    ]
    hours, usd = re.search(r"^total: ([\d.]+) hours, ([\d.]+) USD", cost, re.M).groups()
    facts = {
        "commit": commits.pop(),
        "method": {
            "nodes": constant("terraform/main.tf", r"node_count = (\d+)"),
            "seats_per_second": constant("load.js", r"^const RATE = (\d+)"),
            "slow_means_failed_after_s": constant("bookings.awk", r"SLOW = (\d+)"),
            "good_seats_in_a_row": constant("bookings.awk", r"IN_A_ROW = (\d+)"),
            "node_off_minutes": constant("failure_test.sh", r"^OFF=(\d+)") // 60,
            "requests_per_second": [2 * constant("load.js", r"^const RATE = (\d+)"), 3 * constant("load.js", r"^const RATE = (\d+)")],
            "user_c_asks_later_s": constant("failure_test.sh", r"^LATE=(\d+)"),
            "timeout_s": constant("load.js", r"TIMEOUT \|\| (\d+)"),
        },
        "rounds_finished": len(finished),
        "runs_total": len(runs),
        "runs_counted": len(valid),
        "runs_bad": sum(not run["valid"] for run in runs),
        "table": {
            test: {
                setup: {"valid_runs": len(some), "failed": spread([r["failed"] for r in some]), "recovery_s": spread([r["recovery_s"] for r in some]), "longest_gap_s": spread([r["longest_gap_s"] for r in some]), "runs_that_failed_again": sum(r["seats_failed_after_recovery"] > 0 for r in some)}
                for setup in ("basic", "hardened")
                if (some := [r for r in valid if (r["setup"], r["test"]) == (setup, test)])
            }
            for test in TESTS
            if any(r["test"] == test for r in valid)
        },
        "totals_counted_runs": {name: total(valid, name) for name in counts},
        "totals_all_runs": {name: total(runs, name) for name in counts},
        "runs": runs,
        "hardened_logs": [read_log(run) for run in valid if run["setup"] == "hardened" and run["test"].endswith("-node")],
        "basic_back_after_power_on": [back_after_power_on(run) for run in valid if run["setup"] == "basic" and run["test"] == "db-node"],
        "phase3_db_crash": [read_run(RESULTS / f"phase3-{setup}-db-crash-1.txt") for setup in ("basic", "hardened")],
        "phase3_hardened_app_node": [read_run(RESULTS / f"phase3-hardened-app-node-{n}.txt") for n in (1, 2)],
        "cost": {
            "usd_per_hour": float(re.search(r"List price: ([\d.]+)", cost)[1]),
            "sessions": sessions,
            "hours": float(hours),
            "usd": float(usd),
        },
    }
    facts = plain(facts)
    (RESULTS / ("facts.json" if PREFIX == "phase4" else f"{PREFIX}-facts.json")).write_text(json.dumps(facts, indent=1) + "\n", encoding="utf-8", newline="\n")
    print(table(facts))
    if PREFIX == "phase4" and README.exists():
        text = README.read_text(encoding="utf-8")
        new = re.sub(r"(<!-- table from facts.py -->\n).*?(<!-- end -->)", lambda m: f"{m[1]}{table(facts)}\n{m[2]}", text, flags=re.S)
        README.write_text(new, encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
