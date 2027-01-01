# SeatOps

SeatOps runs a seat booking API on a small Kubernetes cluster in Azure, breaks parts of the cluster on purpose while people book seats, and measures what goes wrong.

It compares two setups of the same app. **Basic** has one copy of the app and one copy of the database. **Hardened** has 3 of each, with automatic failover. The question is simple: what do the extra copies buy, and what do they not buy?

The booking API is [LastSeat](https://github.com/cliveajerry-hue/lastseat), an earlier project of mine. This repo is about running it, not about the app.

## The short answer

- **No confirmed booking was lost and no seat was sold twice**, in any run of either setup.
- **Extra copies help when a whole machine dies.** With the database machine off, basic could not sell seats until the machine was back. Hardened switched to another copy by itself and sold seats again after 98.5 s (median).
- **They do not make it instant.** A minute and a half without bookings is still a real outage.
- **Hardened has a weakness.** When a machine *without* the main database died, bookings stopped for 46.0 s in 1 of 3 runs, because the main database shut itself down. The median of 1.5 s hides that. See [what broke and why](#what-broke-and-why).
- **They hardly help when one process crashes.** Kubernetes restarts it in seconds in both setups.

## How it is built

```mermaid
flowchart TB
    k6["k6 on my laptop<br/>books seats and writes down every answer"] -->|HTTPS| lb["Azure load balancer<br/>asks every node every 5 s if it is alive"]
    subgraph cluster["k3s cluster, 3 virtual machines in Azure"]
        subgraph n1["Node 1"]
            t1[Traefik] --> a1["LastSeat<br/>(hardened only)"]
            d1[("Main database")]
        end
        subgraph n2["Node 2"]
            t2[Traefik] --> a2[LastSeat]
            d2[("Standby database<br/>(hardened only)")]
        end
        subgraph n3["Node 3"]
            t3[Traefik] --> a3["LastSeat<br/>(hardened only)"]
            d3[("Standby database<br/>(hardened only)")]
            m["Redis, Prometheus, Grafana"]
        end
    end
    lb --> t1 & t2 & t3
    a1 & a2 & a3 --> d1
    d1 -.->|copies every booking| d2 & d3
```

- **Terraform** creates 3 virtual machines, the network, the firewall and the load balancer.
- **k3s**, a small Kubernetes, runs on all 3 machines. Each one can take over the control of the cluster.
- **CloudNativePG** runs PostgreSQL. In hardened, a booking only counts when the main copy and at least one standby have saved it.
- **cert-manager** gets a real HTTPS certificate from Let's Encrypt.
- **GitHub Actions** builds the app image, tests the scripts, scans for secrets and checks once a day that no cluster was left running. It cannot deploy.

All differences between the two setups are in one file, [cluster/hardened/kustomization.yaml](cluster/hardened/kustomization.yaml).

## Results

3 rounds per setup, alternating between basic and hardened, all from one commit and one cluster. Each cell shows the median, with the lowest and highest in brackets. If all runs gave the same number, there is only that number.

<!-- table from facts.py -->
| Test | Basic: failed requests | Basic: recovery | Hardened: failed requests | Hardened: recovery |
|---|---|---|---|---|
| No failure | 0 | nothing failed | 0 | nothing failed |
| App process killed | 3 (2 to 4) | 1.0 s (0.5 s to 1.5 s) | 2 (1 to 2) | 1.0 s (0.5 s to 1.0 s) |
| Main database process killed | 35 (32 to 37) | 9.0 s (8.0 s to 9.5 s) | 34 (28 to 36) | 9.0 s (7.5 s to 9.0 s) |
| Node with the basic app pod off | 1384 (1382 to 1395) | 346.0 s (345.5 s to 349.0 s) | 2 (1 to 139) | 1.5 s (0.5 s to 46.0 s) |
| Node with the main database off | 2140 (2120 to 2152) | not back | 393 (385 to 406) | 98.5 s (96.5 s to 102.0 s) |
<!-- end -->

"Not back" means that bookings did not work again while the machine was off, which was 8 minutes. That time was our choice, so the number of failed requests in that row is too.

**How to read it**

- k6 offers 2 new seats per second. Users A and B ask for the same seat at the same moment, so exactly one of them must get it. User C asks for the same seat 120 s later and must be refused if it is sold.
- A request failed if the answer was not "booked" or "already taken", or if it took more than 10 s. The table counts users A and B.
- Recovery runs from the first failed seat to the start of 60 seats in a row that were sold right.
- "No failure" is a check of the test itself. One failed request there makes the run bad, so it can only show 0.

**After every run, each answer was compared with the database.**

| All 33 runs together | |
|---|---|
| Bookings that LastSeat confirmed | 23,542 |
| Confirmed bookings missing in the database | 0 |
| Seats sold twice | 0 |
| Requests without a clear answer, an error or a timeout | 18,009 |
| Of those, bookings that were saved anyway | 5 |

The last row matters to a customer. 5 times somebody saw an error, but the seat was theirs.

**Bad runs.** 3 of the 33 runs do not count. The rule was: a run is bad if two other websites both fail more than once in a row, because then the laptop may have been offline. Each bad run was repeated once. They are not in the table, and here is what they showed:

| Bad run | Failed requests | Recovery |
|---|---|---|
| [Basic, app process killed](results/phase4-basic-app-crash-2.txt) | 0 | nothing failed |
| [Basic, node with the app pod off](results/phase4-basic-app-node-2.txt) | 1,366 | 341.5 s |
| [Hardened, no failure](results/phase4-hardened-none-2.txt) | 0 | nothing failed |

In all three, programs on Windows lost the network for about half a minute, while k6, which runs in Linux on the same laptop, kept getting normal answers. So the numbers are probably fine, and they would not change a conclusion. I do not know the cause.

This is one failover on the dashboard. Node 1 goes off, bookings fail (red), and the database copy on node 2 becomes the main one:

![Grafana dashboard during a failover](results/phase4-hardened-db-node-3.png)

Every number in this README comes from [results/facts.json](results/facts.json). [facts_test.py](facts_test.py) recalculates that file from the raw answers, with code of its own, and fails if this README uses a number that is not in it. The rules were written down in [PLAN.md](PLAN.md) before the first final run.

## What broke and why

**Losing the database machine in basic.** The data is on the disk of that machine, so the database cannot move. Bookings came back only after the machine did.

**Losing the app machine in basic: 346.0 s.** Kubernetes waits five minutes before it gives up on a dead machine ([documentation](https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/)). Only then did the app start somewhere else. Both setups keep this default.

**Losing the database machine in hardened: 98.5 s.** Most of that is waiting, not switching ([log](results/phase4-logs-hardened-db-node-1.txt)):

1. For 76 to 81 s after the power off, the database operator could not reach the main copy and waited for Kubernetes to call the machine dead.
2. Then the chosen standby waited 16 s for a lock that the dead copy still held.
3. Becoming the main copy took 1 s. After that, some bookings still failed until the app had new connections.

**The weakness in hardened.** Node 2 went off. The main database was on node 1, which kept running. In round 2 it still shut itself down for 32 s ([log](results/phase4-logs-hardened-app-node-2.txt)). The main copy must renew a lease through the Kubernetes API. When it cannot, it stops on purpose, so that there are never two main databases. The API did not answer in time, although two of its three copies were alive.

- It happened in 1 of 3 final runs. Recovery took 0.5 s, 46.0 s and 1.5 s. Both runs of this test in an earlier phase also had an outage, 57.5 s and 57.0 s. Logs exist only for the second one, and they [show the same thing](results/phase3-logs-hardened-app-node-2.txt). The first one was a bad run by the rule above.
- My best guess is that the database still had a connection to the API copy on the dead machine. I did not prove that.
- I left the setup as it was and did not tune it until the numbers looked good. The next step would be to test a longer lease or a faster switch to a live API copy.

**Killing the database process.** In both setups it restarted in place in about 9 s. No standby took over, so the extra copies did not help here. In an earlier single run hardened looked faster, 3.5 s against 8.5 s. That was chance, and it is why there are 3 rounds.

**Killing the app process.** Few requests failed in either setup. In basic, about 20 more answers were right but took more than 2 s, because there was no second copy.

## Limits

- **3 runs per test.** That shows how much the results vary, but it is not enough for a probability. "1 of 3" does not mean one time in three.
- **A small load.** 4 to 6 requests per second say nothing about a busy site.
- **One region, no availability zones.** My student subscription blocks two of the three zones for this machine size. A failure of the whole data center would take down both setups.
- **The start is always the same.** The main database, the operator and the leaders of Kubernetes and etcd are all on node 1. So "database machine off" is close to the worst case for both setups.
- **Alerts notify nobody.** They only show on the dashboard.
- **Not tested:** two machines off, a lost disk, a network cut between live machines, Redis down, a restore from a backup (there are no backups), an upgrade during load, and attacks.

## Cost

The cluster costs 0.3131 USD per hour at list price. All sessions of this project together ran 12.78 hours and cost about 4.00 USD, without network traffic ([results/cost.txt](results/cost.txt)). The times come from the Azure activity log. It is an estimate and not an invoice. The cluster only exists while I test, and a timer on the laptop destroys it if I forget.

## Rebuild it

You need an Azure subscription with room for 3 `Standard_B2as_v2` machines in `belgiumcentral`, and on Windows: Git Bash, the [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli), [Terraform](https://developer.hashicorp.com/terraform/install) `1.17.3` and [kubectl](https://kubernetes.io/releases/download/) `1.37`. The failure tests also need Python and Docker inside WSL.

```bash
az login
# once per subscription
for p in Compute Network Storage; do az provider register -n Microsoft.$p; done

git clone https://github.com/cliveajerry-hue/seatops.git && cd seatops
./seatops.sh plan                                  # shows what it would create
./seatops.sh up                                    # asks for a yes, then about ten minutes
./seatops.sh setup hardened                        # or basic
./lastseat_check.sh results/my-check.txt           # books seats over HTTPS and checks them
./failure_test.sh hardened none db-node            # optional, about 30 minutes
./seatops.sh down                                  # asks for a yes, then destroys it
./seatops.sh status                                # shows what is still there and what it costs
```

The cluster costs money until `down` is finished. `down` keeps one small storage account with the Terraform state in `seatops-state-rg`.

`up` puts SSH and the Kubernetes API behind a firewall that only lets in your own IP address. If that address changes, run `up` again. The first `up` asks Let's Encrypt for a certificate and saves it outside the repo, in `~/.seatops`.

All commands are in [CLAUDE.md](CLAUDE.md). The design and the reasons for it are in [PLAN.md](PLAN.md).

## How it was made

I built SeatOps with [Claude Code](https://claude.com/claude-code) as a pair programmer. It wrote most of the code and ran the tests. I set the goals, the limits, the budget and the rules, and decided what to build and what to leave out. Before the final runs, a separate Claude session with no earlier context reviewed the code and the rules, and another one checked the results. CLAUDE.md holds the rules it had to follow, for example that result files are never edited by hand and that bad runs are kept.
