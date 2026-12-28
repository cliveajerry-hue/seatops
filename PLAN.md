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

### Memory per node

A node has 7.7 GB usable, and an idle Ubuntu node uses about 0.5 GB (`results/phase0-nodes.txt`). The k3s number comes from the [k3s resource profiling page](https://docs.k3s.io/reference/resource-profiling). The others are estimates until phase 3 measures them.

| Part | GB |
|---|---|
| Ubuntu | 0.5 |
| k3s server with etcd | 1.6 |
| Traefik, DNS, node metrics | 0.2 |
| PostgreSQL copy | 0.5 |
| LastSeat and Redis | 0.3 |
| Heaviest extra on one node (Prometheus) | 0.6 |
| Busiest node | 3.7 |
| Spare on the busiest node | 4.0 |

With one node dead, the other two need about 7.5 GB of their 15.4 GB.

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

- Must fix: k3s runs one copy of CoreDNS (`results/phase1-cluster.txt`). LastSeat finds PostgreSQL and Redis by name, so names could stop working when the node with that copy dies. Run a copy on every node. The phase 1 page did not need cluster DNS, so its node test does not show this problem
- Basic: one app pod and one PostgreSQL copy
- Hardened: several app pods spread over nodes, and PostgreSQL with CloudNativePG, 3 copies and synchronous commits
- GitHub Actions signs in to Azure with OIDC through a managed identity, with no stored keys
- Done when both setups take bookings and can be swapped with one command

### Phase 3: monitoring and failure tests

- Prometheus and Grafana with memory limits
- Kill an app pod, a node and the main database while k6 sends bookings, for both setups
- A check that compares what k6 was told with what is in the database, to find lost and double bookings
- Done when every test runs from a script and writes a result file

### Phase 4: frozen final session

- Code is frozen at one commit. All final runs come from that commit in one session
- Done when the raw result files are committed

### Phase 5: README and release

- README with the results, each number taken from a committed file
- Tag and release
