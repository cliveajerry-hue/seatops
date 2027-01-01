#!/usr/bin/env python3
"""Recalculates every number in results/facts.json from the raw answers of k6 and the bookings in the database.

It shares no code with bookings.awk or facts.py. What is only in the .txt of a run, like the reason of a bad run, is compared
with that text. It also checks that the README has the same table and uses no number that
is not in facts.json. Usage: python facts_test.py [trial]
"""
import datetime
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).parent
PREFIX = sys.argv[1] if len(sys.argv) > 1 else "phase4"
facts = json.loads((HERE / "results" / ("facts.json" if PREFIX == "phase4" else f"{PREFIX}-facts.json")).read_text(encoding="utf-8"))
checked = 0


def same(what, claimed, found):
    global checked
    checked += 1
    assert claimed == found, f"{what}: facts.json says {claimed}, the raw files say {found}"


def arrivals(answers):
    """When users were told that they have a seat, in ms."""
    return sorted(start + took * 1000 for _, _, start, status, took, *_ in answers if status == "201")


def told(file):
    lines = (HERE / file.replace(".txt", ".tsv")).read_text(encoding="utf-8").splitlines()
    return arrivals((a, b, int(start), status, float(took)) for a, b, start, status, took, *_ in (line.split("\t") for line in lines))


def recount(file, is_phase3=False):
    """The rules of PLAN.md, written a second time."""
    text = (HERE / file).read_text(encoding="utf-8")
    raw = HERE / file.replace(".txt", ".tsv")
    given = re.search(r"^given to bookings.awk: (.*)$", text, re.M)
    if not given and not is_phase3:
        return None
    asked = [line.split("\t") for line in raw.read_text(encoding="utf-8").splitlines()]
    answers = [(user, int(seat), int(start), status, float(took), booking) for user, seat, start, status, took, booking, _, _ in asked]
    right = lambda a: a[3] in ("201", "409") and a[4] <= 10
    ab = [a for a in answers if a[0] in "AB"]
    failed = [a for a in ab if not right(a)]
    sold_at = arrivals(answers)
    result = {
        "longest_gap_s": round(max(later - earlier for earlier, later in zip(sold_at, sold_at[1:])) / 1000, 1),
        "requests": len(ab),
        "failed": len(failed),
        "slow_answers": len([a for a in ab if right(a) and a[4] > 2]),
        "longest_failed_wait_s": round(max([a[4] for a in failed] or [0]), 1),
        "confirmed": len([a for a in answers if a[3] == "201"]),
        "unknown": len([a for a in answers if a[3] not in ("201", "409")]),
    }
    if is_phase3:  # Phase 3 did not save the bookings of the database, nor when the node was switched on, so these come from its text
        line = lambda name: re.search(rf"^{name}: (.*)$", text, re.M)[1]
        unknown, saved = re.fullmatch(r"(\d+), of which saved: (\d+)", line("unknown bookings")).groups()
        assert int(unknown) == result["unknown"]
        return result | {"recovery_s": float(re.fullmatch(r"([\d.]+) s", line("recovery time"))[1]), "seats_failed_after_recovery": 0, "unknown_saved": int(saved),
                         "seats_not_sold_right": int(line("seats not sold right the first time").split()[0]), "lost": int(line("lost bookings")), "double": int(line("double bookings"))}
    settings = {key: float(number) for key, number in (pair.split("=") for pair in given[1].split())}

    sold, broken, begins = {}, set(), {}
    for user, seat, start, status, _, _ in ab:
        begins[seat] = start
        sold[seat] = sold.get(seat, 0) + (status == "201")
    broken = {a[1] for a in failed}
    seats = range(1, int(settings["seconds"]) * 2 + 1)
    fine = [seat not in broken and sold[seat] == 1 for seat in seats]
    result["seats_not_sold_right"] = fine.count(False)
    until = settings.get("off_until", float("inf"))
    window = [i for i, seat in enumerate(seats) if begins[seat] < until]
    first = next((i for i in window if not fine[i]), None)
    if first is None:
        result |= {"recovery_s": 0.0, "seats_failed_after_recovery": 0}
    else:
        back = next((i for i in window if i > first and i + 59 <= window[-1] and all(fine[i : i + 60])), None)
        result["recovery_s"] = "not back" if back is None else float(f"{(begins[back + 1] - begins[first + 1]) / 1000:.1f}")
        result["seats_failed_after_recovery"] = 0 if back is None else len([i for i in window if i > back and not fine[i]])

    saved, active = {}, {}
    for line in (HERE / file.replace(".txt", "-bookings.tsv")).read_text(encoding="utf-8").splitlines():
        booking, seat, user, state = line.split("\t")
        saved[user, int(seat)] = booking if state == "active" else None
        active[int(seat)] = active.get(int(seat), 0) + (state == "active")
    sales = {}
    for user, seat, _, status, _, _ in answers:
        sales[seat] = sales.get(seat, 0) + (status == "201")
    result["lost"] = len([a for a in answers if a[3] == "201" and saved.get(a[:2]) != a[5]])
    result["double"] = len([seat for seat in sales if sales[seat] > 1 or active.get(seat, 0) > 1])
    result["unknown_saved"] = len([a for a in answers if a[3] not in ("201", "409") and a[:2] in saved])
    return result


def middle(values):
    order = sorted(values, key=lambda v: float("inf") if v == "not back" else v)
    half = len(order) // 2
    if len(order) % 2 or "not back" in order:
        median = order[half]
    else:
        median = round((order[half - 1] + order[half]) / 2, 2)
    return {"median": median, "low": order[0], "high": order[-1]}


def numbers(text):
    return {float(n.replace(",", "")) for n in re.findall(r"\d+(?:,\d{3})+|\d+(?:\.\d+)?", text)}


# Every run is in facts.json, and every field of it is right.
rounds_file = (HERE / "results" / f"{PREFIX}-rounds.txt").read_text(encoding="utf-8")
files = {f"results/{p.name}" for p in (HERE / "results").glob(f"{PREFIX}-*.txt") if re.fullmatch(rf"{PREFIX}-(basic|hardened)-.*-\d+\.txt", p.name)}
same("the list of runs", sorted(run["file"] for run in facts["runs"]), sorted(files))
tests = ["none", "db-node"] if PREFIX == "trial" else ["none", "app-crash", "db-crash", "app-node", "db-node"]
both = sorted((setup, test) for setup in ("basic", "hardened") for test in tests)
ran = {}
for n, setup, test in re.findall(rf"^round (\d+): results/{PREFIX}-(basic|hardened)-(.+)-\d+\.txt ", rounds_file, re.M):
    ran.setdefault(int(n), set()).add((setup, test))
finished = [n for n in ran if sorted(ran[n]) == both]
same("finished rounds", facts["rounds_finished"], len(finished))


def check_run(run, round_number, is_phase3=False):
    text = (HERE / run["file"]).read_text(encoding="utf-8")
    valid = "\nRESULT: valid\n" in text
    assert valid != ("BAD RUN" in text), run["file"]
    found = {
        "file": run["file"],
        "round": round_number,
        "setup": run["file"].split("-")[1],
        "test": run["file"].split("-", 2)[2].rsplit("-", 1)[0],
        "valid": valid,
        "why_bad": [line[9:] for line in text.splitlines() if line.startswith("BAD RUN: ")],
        "commit": re.search(r"^Commit: (.*)$", text, re.M)[1],
        "started": re.search(r"^Started: (.*)$", text, re.M)[1],
    } | (recount(run["file"], is_phase3) or {})
    if not is_phase3:
        found["counted"] = valid and round_number in finished
    same(f"{run['file']}: the fields", sorted(run), sorted(found))
    for name in found:
        same(f"{run['file']} {name}", run[name], found[name])


for run in facts["runs"]:
    check_run(run, int(re.search(rf"^round (\d+): {re.escape(run['file'])} ", rounds_file, re.M)[1]))
    same(f"{run['file']} has the frozen commit", run["commit"], facts["commit"])
same("the Phase 3 runs", [run["file"] for run in facts["phase3_hardened_app_node"]], [f"results/phase3-hardened-app-node-{n}.txt" for n in (1, 2)])
same("the Phase 3 crash runs", [run["file"] for run in facts["phase3_db_crash"]], [f"results/phase3-{setup}-db-crash-1.txt" for setup in ("basic", "hardened")])
for run in facts["phase3_db_crash"] + facts["phase3_hardened_app_node"]:
    check_run(run, None, is_phase3=True)

# The steps of an outage in hardened, from the saved logs.
clock = lambda time: datetime.timedelta(hours=int(time[:2]), minutes=int(time[3:5]), seconds=float(time[6:]))
node_runs = [run["file"] for run in facts["runs"] if run["counted"] and run["setup"] == "hardened" and run["test"] in ("app-node", "db-node")]
same("the runs with logs", [entry["file"] for entry in facts["hardened_logs"]], node_runs)
for entry in facts["hardened_logs"]:
    log = (HERE / entry["file"].replace(f"/{PREFIX}-", f"/{PREFIX}-logs-")).read_text(encoding="utf-8").splitlines()
    at = lambda words: next((clock(line.split()[0]) for line in log if words in line), None)
    asked = next(clock(line.split("Z")[0]) for line in (HERE / entry["file"]).read_text(encoding="utf-8").splitlines() if "Z power off of" in line)
    ready = at("database system is ready to accept connections")
    if "app-node" in entry["file"]:
        down = at("Primary should step down")
        found = {"main_database_down_s": round((ready - down).total_seconds()) if down else 0}
    else:
        failover, promote = at("initiating a failover"), at("received promote request")
        found = {"until_failover_s": round((failover - asked).total_seconds()), "until_promotion_s": round((promote - failover).total_seconds()), "promotion_s": round((ready - promote).total_seconds())}
        midnight = datetime.datetime.fromisoformat(re.search(r"^Started: (\S+)T", (HERE / entry["file"]).read_text(encoding="utf-8"), re.M)[1] + "T00:00:00+00:00")
        ready_ms = (midnight + ready).timestamp() * 1000
        found["until_first_booking_s"] = round((min(time for time in told(entry["file"]) if time > ready_ms) - ready_ms) / 1000)
    same(f"the log of {entry['file']}", entry, {"file": entry["file"]} | found)

basic_node_1 = [run["file"] for run in facts["runs"] if run["counted"] and run["setup"] == "basic" and run["test"] == "db-node"]
same("the basic runs without node 1", [entry["file"] for entry in facts["basic_back_after_power_on"]], basic_node_1)
for entry in facts["basic_back_after_power_on"]:
    on = int((HERE / entry["file"]).read_text(encoding="utf-8").split(" off_until=")[1].split()[0])
    same(f"{entry['file']} back after the power on", entry, {"file": entry["file"], "seconds": round((min(time for time in told(entry["file"]) if time > on) - on) / 1000)})

# The table and the totals.
good = [run for run in facts["runs"] if run["counted"]]
same("the rows of the table", sorted((setup, test) for test in facts["table"] for setup in facts["table"][test]), sorted({(run["setup"], run["test"]) for run in good}))
for test, setups in facts["table"].items():
    for setup, row in setups.items():
        some = [recount(run["file"]) for run in good if (run["setup"], run["test"]) == (setup, test)]
        found = {"valid_runs": len(some), "failed": middle([run["failed"] for run in some]), "recovery_s": middle([run["recovery_s"] for run in some]), "longest_gap_s": middle([run["longest_gap_s"] for run in some]),
                 "runs_that_failed_again": len([run for run in some if run["seats_failed_after_recovery"]])}
        same(f"{setup} {test}", row, found)
for key, some in (("totals_counted_runs", good), ("totals_all_runs", facts["runs"])):
    found = [recount(run["file"]) or {} for run in some]
    same(key, facts[key], {name: sum(run.get(name, 0) for run in found) for name in ("confirmed", "lost", "double", "unknown", "unknown_saved")})
same("runs", [facts["runs_total"], facts["runs_counted"], facts["runs_bad"]], [len(files), len(good), len([run for run in facts["runs"] if not run["valid"]])])

# The cost, from the times in the Azure activity log.
when = lambda time: datetime.datetime.fromisoformat(time.replace("Z", "+00:00"))
cost = facts["cost"]
report = (HERE / "results/cost.txt").read_text(encoding="utf-8")
same("the sessions", [[s["created"], s["deleted"]] for s in cost["sessions"]], [list(pair) for pair in re.findall(r"^(\S+Z) (\S+Z) ", report, re.M)])
if PREFIX == "phase4":
    assert "still exists" not in report and any(s["created"] < run["started"] < s["deleted"] for s in cost["sessions"] for run in facts["runs"]), "cost.txt is older than the final runs, run cost_report.sh"
prices = {name: eval(price) for name, price in re.findall(r'price\["(.+?)"\]\s*= ([\d. /]+)', (HERE / "cost.awk").read_text())}  # like 5.8 / 730
rate = 3 * prices["microsoft.compute/virtualmachines"] + 3 * prices["microsoft.compute/disks"] + prices["microsoft.network/loadbalancers"] + prices["microsoft.network/publicipaddresses"]
same("price per hour", cost["usd_per_hour"], round(rate, 4))
hours = [(when(s["deleted"]) - when(s["created"])).total_seconds() / 3600 for s in cost["sessions"]]
for session, length in zip(cost["sessions"], hours):
    assert abs(session["hours"] - length) < 0.006 and abs(session["usd"] - length * rate) < 0.006, session
assert abs(cost["hours"] - sum(hours)) < 0.006 and abs(cost["usd"] - sum(hours) * rate) < 0.006, cost

# The settings of the method, from the frozen scripts.
source = {"nodes": ("terraform/main.tf", "node_count = {}"), "seats_per_second": ("load.js", "const RATE = {};"), "slow_means_failed_after_s": ("bookings.awk", "SLOW = {};"),
          "good_seats_in_a_row": ("bookings.awk", "IN_A_ROW = {};"), "user_c_asks_later_s": ("failure_test.sh", "\nLATE={} "), "timeout_s": ("load.js", "TIMEOUT || {})")}
for name, (file, line) in source.items():
    same(name, line.format(facts["method"][name]) in (HERE / file).read_text(encoding="utf-8"), True)
same("requests_per_second", facts["method"]["requests_per_second"], [2 * facts["method"]["seats_per_second"], 3 * facts["method"]["seats_per_second"]])
same("the settings", len(facts["method"]), 8)
same("node_off_minutes", f"\nOFF={facts['method']['node_off_minutes'] * 60} " in (HERE / "failure_test.sh").read_text(encoding="utf-8"), True)

# The README: the table is the one from facts.json, and every other number in the text is in facts.json too.
readme = HERE / "README.md"
if PREFIX == "phase4" and readme.exists():
    from facts import table  # only to print it the same way, its numbers were checked above
    text = readme.read_text(encoding="utf-8")
    assert f"<!-- table from facts.py -->\n{table(facts)}\n<!-- end -->" in text, "the table in the README is not the one from facts.json, run facts.py"
    values = lambda data: [v for item in (data.values() if isinstance(data, dict) else data) for v in values(item)] if isinstance(data, (dict, list)) else [data]
    known = {float(v) for v in values(facts) if isinstance(v, (int, float)) and not isinstance(v, bool)}
    prose = re.sub(r"```.*?```|`[^`]*`|\]\([^)]*\)|<!--.*?-->|^#+ .*$", " ", text, flags=re.S | re.M)
    prose = re.sub(r"\b(k3s|k6|v\d\S*|Phase \d|user [ABC]|[A-Z]+-\d+|PostgreSQL \d+|Ubuntu [\d.]+|Node \d|node \d|nodes \d)\b", " ", prose)
    strange = sorted(numbers(prose) - known)
    assert not strange, f"numbers in the README that are not in facts.json: {strange}"
    checked += len(numbers(prose))
print(f"facts_test: ok, {checked} checks")
