# SeatOps plan

SeatOps runs the LastSeat booking API (github.com/cliveajerry-hue/lastseat, tag v1.0.0) on a 3-node Kubernetes cluster in Azure. It breaks parts of the cluster on purpose while k6 sends bookings. It then compares a basic setup with a hardened one.

What gets measured: failed requests, recovery time, lost bookings and double bookings.

## Limits

- Azure for Students with the spending limit on. Budget for the whole project: $30.
- 6 vCPUs per region, which cannot be raised. AKS does not fit, so this is a self-managed k3s cluster.
- Everything runs in belgiumcentral. Zones 2 and 3 are blocked for this VM size, so no zone is set.
- The AlertSense demo (`alertsense-rg`) is on the same subscription. Nothing here may touch it.

## Design

- 3 VMs, Standard_B2as_v2 (2 vCPU, 8 GB), Ubuntu 24.04, 32 GB Premium SSD each, no public IP of their own.
- One Standard load balancer with one public IP and a cloudapp.azure.com name that stays the same between rebuilds.
- The load balancer asks the Traefik on each node for `/ping` every 5 seconds. One missed answer takes the node out.
- One Traefik per node, on the node's own ports 80 and 443. It sends to the page through its Service, which prefers the copy on the same node, so a live node does not send requests to a dead one. By default Traefik goes straight to pod addresses and ignores that preference, so each Service needs the annotation `traefik.io/service.nativelb: "true"`.
- Ports 80 and 443 are open to everyone. SSH and the Kubernetes API are open only to the current home IP.
- Terraform state is in Azure Storage in `seatops-state-rg`, locked during changes, with Azure sign-in and no storage keys.
- k6 runs on the laptop, so killing a node cannot kill the test.

### Basic and hardened

`./seatops.sh setup basic` and `./seatops.sh setup hardened` delete LastSeat with all its data and start it again with the same clean test data: one event with 2,000 free seats and no users (500 until Phase 2). These are all the differences, and `cluster/hardened/kustomization.yaml` holds nothing else.

| | Basic | Hardened |
|---|---|---|
| App pods | 1 | 3, never two on one node |
| PostgreSQL copies | 1 | 3, never two on one node, with automatic failover |
| When a commit counts | saved on the only copy | saved on the main copy and at least 1 standby |
| Which copy may take over | there is no other | only one that surely has every confirmed commit |
| Follows from the pod count | 10 database connections | 30 database connections |

The same in both: where the first app pod, the main database and Redis prefer to run (nodes 2, 1 and 3), the LastSeat image, PostgreSQL 17.12 through CloudNativePG 1.31.0, database settings, resources per pod, health checks, disruption budget rules, test data, one Redis, 3 copies of DNS and 3 copies of the CloudNativePG operator.

- **Commits in hardened** use `method: any`, `number: 1`, `dataDurability: required` and `failoverQuorum: true` ([replication](https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/replication.md), [failover quorum](https://github.com/cloudnative-pg/cloudnative-pg/blob/v1.31.0/docs/src/failover.md)). With one node down there is still one standby, so commits can go on. In the Phase 3 tests bookings still stopped for about a minute or more first. With two down, bookings stop instead of being confirmed on a single copy.
- **The operator does the failover**, so it runs 3 copies, one per node. By default it runs one. If that one died together with the main database, nothing would fail over until Kubernetes started it again on another node, after about 5 minutes.
- **DNS** runs on every node, and each node asks its own copy first.
- **Dead connections.** LastSeat has no time limit on a query, so one on a dead connection could hang for about 15 minutes, the Linux default. Both setups add `?command_timeout=5` to `DATABASE_URL`, which the driver accepts. If all 10 connections of a pod are stuck, a request can also wait up to 30 seconds for a free one. LastSeat has no setting for that. In Phase 3 no request hung for 15 minutes. The longest waits are under Phase 3.
- **Health checks** ask for `/openapi.json`. LastSeat's `/health` fails when Redis is down, so it would take every app pod out because of a cache.
- **Migrations and test data** are made by one Job before the app starts. The app pods do not migrate.
- **Secrets.** The operator makes the database password in the cluster. `seatops.sh` makes the JWT key and sends it to the cluster over stdin. Both are new at every switch. Neither is in git, in a log, in a local file or in the Terraform state.
- **The image** is built from the v1.0.0 tag by GitHub Actions, public, and pinned by digest.

**A dead node in basic.** Kubernetes waits about 5 minutes before it moves pods away from a dead node ([taints and tolerations](https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/)). Both setups keep that default. For basic it means:

- If the node with the app pod dies, nobody can book until a new pod starts on another node, after about 5 minutes. Hardened has app pods on the other nodes.
- If the node with the database dies, nobody can book until that node is back, however long that takes. The data is on that node's disk, so the database cannot move. If the disk is lost, the bookings are lost.

**Bookings with no clear answer.** When a booking times out, LastSeat answers with an error but the booking may still have been saved, for example when the database saved it and the answer got lost. Phase 3 counts every such booking as "unknown" and looks it up in the database. It never counts one as lost. A lost booking is one that LastSeat confirmed and that is not in the database.

### GitHub Actions

**GitHub Actions builds, tests and runs the nightly check. It does not deploy.** `up`, `setup` and `down` run only from the laptop.

- It builds the LastSeat image, checks the Terraform files and scripts, and scans for secrets and unsafe settings.
- The nightly check signs in to Azure with OIDC, with no stored key, and fails if `seatops-rg` was left running.
- It cannot deploy, because SSH and the Kubernetes API are open only to the home IP. Creating `seatops-rg` would also need write access to the whole subscription, and that includes `alertsense-rg`.
- Its identity `seatops-github` is in `seatops-state-rg`, so `down` does not remove it. Only the main branch of this repo can use it. Its one role is Reader on the subscription. It can see `alertsense-rg` but cannot change anything.

### Memory per node

A node has 7.7 GB usable. Memory in use on each node in MB, just after the booking check (`results/phase2-basic-1.txt`, `results/phase2-hardened.txt`, `results/phase2-basic-2.txt`):

| Setup | Node 1 | Node 2 | Node 3 |
|---|---|---|---|
| Basic, first run | 1613 | 1362 | 1434 |
| Hardened | 1676 | 1495 | 1438 |
| Basic, second run | 1635 | 1413 | 1355 |

This is with almost no load. Under load, PostgreSQL may grow to its limit of 1 GB, LastSeat to 768 MB and Redis to 128 MB. Each login or registration uses 64 MB for a moment. If the busiest node reached all three limits it would use about 3.4 GB, and about 4.0 GB with an estimated 0.6 GB for Prometheus.

With one node dead, the PostgreSQL and LastSeat pods of that node do not pile onto the others, because no node may run two of a kind. In hardened they wait for the node to come back.

Phase 3 measured memory with `free` while k6 sent bookings. "Under load" is the highest of the 5 valid runs, read once per run, 25 seconds after the first booking. "Node off" was read once per run, 7 minutes after the power off. All in MB, from the `results/phase3-*.txt` files that `results/phase3-summary.txt` names.

| Setup | When | Node 1 | Node 2 | Node 3 |
|---|---|---|---|---|
| Basic | Under load | 1718 | 1398 | 1717 |
| Basic | Node 2 off | 1752 | off | 1834 |
| Basic | Node 1 off | off | 1415 | 1858 |
| Hardened | Under load | 1764 | 1543 | 1957 |
| Hardened | Node 2 off | 1616 | off | 2016 |
| Hardened | Node 1 off | off | 1616 | 1975 |

Node 3 also runs Prometheus and Grafana, limited to 512 MB and 384 MB. The most in use was 2016 MB of 7882 MB. The load is small, 4 to 6 requests per second, so this says nothing about a busy site.

The basic and hardened setups still run one at a time, so they do not compete for CPU. These VMs slow to 40% CPU when their credits run out ([Basv2 sizes](https://learn.microsoft.com/en-us/azure/virtual-machines/sizes/general-purpose/basv2-series)), so every run records the credits left.

### Cost

List prices are in `cost.awk`.

| Item | USD per hour |
|---|---|
| 3 VMs | 0.2592 |
| 3 disks | 0.0239 |
| Load balancer | 0.0250 |
| Public IP | 0.0050 |
| Total | 0.3131 |

$30 covers about 95 hours. Every session ends with `./seatops.sh down`.

## Phases

One phase per session.

### Phase 0: Terraform

- [x] Design checked against current docs
- [x] Terraform, state storage, scripts and CI written
- [x] Created, all 3 VMs reached over SSH, destroyed, nothing left except the state storage

### Phase 1: k3s and HTTPS

- [x] k3s on all 3 nodes with embedded etcd, using Gateway API through the Traefik that comes with k3s
- [x] cert-manager with Let's Encrypt. Staging for tests, production once
- [x] Let's Encrypt allows 5 certificates per exact name every 7 days ([rate limits](https://letsencrypt.org/docs/rate-limits/)), so the real certificate is saved between sessions, outside this repo. A rebuilt cluster served the same serial number and made no certificate request (`results/phase1-rebuild.txt`)
- [x] A test page answers over HTTPS and the cluster survives losing one node

An idle node uses 1.2 to 1.5 GB in total with k3s, Traefik, cert-manager and the page (`results/phase1-cluster.txt`). Ubuntu alone used about 0.5 GB.

Each node was powered off once, with one request per second from the laptop. This is a DEV check with one run per node, not a final result (`results/phase1-node-test.txt`, raw logs next to it).

| Node off | Requests | Failed | Recovery in seconds |
|---|---|---|---|
| 1 | 183 | 1 | 1.0 |
| 2 | 182 | 2 | 4.0 |
| 3 | 188 | 1 | 1.0 |

`results/phase1-cluster-bad-1.txt` is a bad run. It asked etcd for its health on port 2379, where k3s gives no answer to that question, so the health lines are empty. The rest of that run shows the same as the good one.

### Phase 2: LastSeat, basic and hardened

- [x] DNS runs on every node. The setting survived a k3s restart on all 3 nodes (`results/phase2-dns.txt`)
- [x] Both setups take bookings on the live HTTPS address, and one command switches between them. Basic, hardened and basic again passed the same check, each from clean test data (`results/phase2-basic-1.txt`, `results/phase2-hardened.txt`, `results/phase2-basic-2.txt`)
- [x] A second user could not hold, book or cancel a seat that someone else had
- [x] `command_timeout=5` works. With the seat locked by psql, a confirm failed after 5.45, 5.41 and 5.39 seconds in the three runs, and the next request worked. This tests a slow query, not a dead connection
- [x] In hardened, the main database pod was deleted once while the laptop booked seats
- [x] GitHub Actions signs in to Azure with OIDC and runs the nightly check

The pod delete is a DEV check with one run, not a final result (`results/phase2-failover.txt`, every answer in `results/phase2-failover.tsv`). A deleted pod shuts down cleanly, so this is easier than a dead node.

| Measured | Result |
|---|---|
| First failed request after the delete | 1.0 s |
| Bookings back after the delete | 4.8 s |
| Confirmed bookings, and how many were missing | 36, none missing |
| Unknown bookings, and how many were saved | 2, none saved |
| Seats booked twice | 0 |

### Phase 3: monitoring and failure tests

- [x] Prometheus and Grafana run in the cluster with memory limits, with no public address. `./dashboard.sh` opens the dashboard
- [x] One command runs every failure test in one setup while k6 sends bookings: `./failure_test.sh basic` or `./failure_test.sh hardened`
- [x] Every booking k6 was told about is compared with the database. `./bookings_test.sh` proves that the comparison finds a lost, a double and an unknown booking
- [x] Two alerts fire and clear: `BookingsFailing` and `NodeDown` (`results/phase3-alerts.txt`). They notify nobody

**These are DEV checks with one valid run per test, not final results.** They show what happens, not how much it varies. All numbers are in `results/phase3-summary.txt`, which names the file of each run.

| Test | Basic: failed requests | Basic: recovery | Hardened: failed requests | Hardened: recovery |
|---|---|---|---|---|
| No failure | 0 | nothing failed | 0 | nothing failed |
| App process killed | 3 | 1.0 s | 1 | 0.5 s |
| Main database process killed | 32 | 8.5 s | 14 | 3.5 s |
| Node with the basic app pod off | 1394 | 349.5 s | 163 | 57.0 s |
| Node with the main database off | 2165 | not back while the node was off, 8.0 minutes | 384 | 97.0 s |

Lost bookings: 0 in every run. Double bookings: 0 in every run. Unknown bookings are in the summary file. One of them, in the hardened test with the database node off, had been saved. So had 5 in a bad run (`results/phase3-hardened-app-node-1.txt`).

**How it is measured**

- k6 offers 2 new seats per second. Users A and B ask for the same seat at the same moment, and user C asks for it 120 s later. Every request uses a new connection.
- A request failed if the answer was not 201 or 409, or took more than 10 s. Failed requests and recovery count A and B only.
- Recovery runs from the first failed seat to the start of the first 60 seats in a row that were sold right.
- The first two failures kill a process with SIGKILL, and it restarts on the same node. No pod is deleted or lost.
- The node tests power a node off without a shutdown for 8 minutes. Node 2 has the basic app pod. In hardened it also has one of 3 app pods and a standby. Node 1 has the main database, the Kubernetes controller leader and the database operator leader.

**What the tests showed**

- **Hardened still stops when a node with only a standby dies.** Node 2 went off, node 1 kept running, and bookings failed for 57.0 s. The main database on node 1 could not reach the Kubernetes API to renew its lease, so it shut itself down and started again (`results/phase3-why-db-1-restarted.txt`). The bad run of the same test also shows 57.5 s (`results/phase3-hardened-app-node-1.txt`). Which API server the database was connected to was not recorded, so this may not happen every time.
- **A failover after a dead node is slow.** The node was powered off at 08:53:50 UTC, the operator started the failover by 08:55:06 and the new main database was seen at 08:55:23 (`results/phase3-hardened-db-node-1.txt`). In Phase 2, deleting the pod cleanly took 4.8 s.
- **Killing the database process causes no failover.** It restarts in place in both setups. 8.5 s against 3.5 s is one run each of the same thing, so it does not show that hardened is faster.
- **In basic, recovery after losing the database node only depends on when the node comes back.** After losing the app node it took 349.5 s, close to the 5 minutes that Kubernetes waits before it moves a pod.
- **Recovery time hides slow answers.** After the app process was killed in basic, 21 right answers took more than 2 s, the longest 7.3 s. In hardened there were none.
- **A node that comes back can fail a request.** One request failed on its certificate just after node 2 was switched on again (`results/phase3-basic-app-node-1.txt`).

**Requests at the start of a node failure.** These are the requests of A and B from the first 5 s of the outage, when connections to the dead node were still in use. k6 gives up after 45 s.

| Node off | Basic | Hardened |
|---|---|---|
| Node with the basic app pod | 30.4 to 45.0 s | 0.4 to 12.0 s |
| Node with the main database | 5.4 to 16.9 s | 7.4 to 14.4 s |

**Bad runs, kept**

- `results/phase3-basic-none-1.txt`: the check for the downloaded app image used an option that does not exist on the node. No load was sent.
- `results/phase3-basic-db-node-1.txt`: the check that the laptop is online failed for 31 s in a row. The run shows 2139 failed requests and no recovery in 8.0 minutes.
- `results/phase3-hardened-app-node-1.txt`: the same check failed for 58 s in a row. The run shows 191 failed requests and 57.5 s.

The dashboard during four node tests: `results/phase3-basic-app-node-1.png`, `results/phase3-basic-db-node-2.png`, `results/phase3-hardened-app-node-2.png` and `results/phase3-hardened-db-node-1.png`. No number above comes from it.

**Not tested:** two nodes down, a lost disk, a cut network between live nodes, Redis down, a busy site, and more than one valid run per test.

### Phase 4: frozen final session

- Code is frozen at one commit. All final runs come from that commit in one session
- Done when the raw result files are committed

### Phase 5: README and release

- README with the results, each number taken from a committed file
- Tag and release
