# SeatOps

## How to run things

Run from Git Bash on Windows, signed in with `az login`. `kubectl` 1.37 must be on the PATH ([download](https://kubernetes.io/releases/download/)).

- `./seatops.sh plan` shows what would change. The first time it also creates the state storage
- `./seatops.sh up` creates everything, up to the test page on HTTPS. Run it again when the home IP changes, and it updates the firewall
- `./seatops.sh setup basic` or `./seatops.sh setup hardened` wipes LastSeat with its data and starts it in that setup
- `./seatops.sh down` destroys everything except the state storage
- `./seatops.sh status` lists what is running and its cost per hour
- `./seatops.sh ssh 1` opens a shell on node 1 (also 2 and 3)
- `kubectl --kubeconfig ~/.kube/seatops.yaml get nodes` talks to the cluster. `up` writes that file and `down` removes it
- `./cluster_check.sh` checks a running cluster and writes `results/phase1-cluster.txt`
- `./node_test.sh` powers off each node in turn while the laptop sends requests, about 10 minutes
- `./lastseat_check.sh FILE` books seats over HTTPS and writes a result file. Run it right after `setup`
- `./failover_check.sh` deletes the main database pod once while the laptop books seats. Hardened only
- `./failure_test.sh basic` or `./failure_test.sh hardened` runs every failure test in one setup while k6 books seats, about 70 minutes, and prints a table. Add test names to run only those. k6 runs in Docker inside WSL
- `./final.sh DEADLINE` runs the final rounds in both setups by the rules in PLAN.md, about 7 hours. `TRIAL=1 ./final.sh DEADLINE` is a short trial
- `./cost_report.sh` writes `results/cost.txt` from the Azure activity log. Run it a while after `down`
- `python facts.py` collects every number in `results/facts.json` and fills the table in README.md. `python facts_test.py` recalculates them from the raw files
- `./summary.sh` puts the Phase 3 failure tests next to each other in `results/phase3-summary.txt`. `./alert_history.sh FROM FILE` saves when the alerts fired. `./why_restarted.sh` prints why a database process ended. `./log_story.sh FROM TO FILE` saves what the database and LastSeat logged
- `./dashboard.sh` opens Grafana on `http://localhost:3000`. `./dashboard.sh FROM TO FILE.png` saves a picture
- `./bookings_test.sh` tests the comparison with the database and the online check, `wsl -e ./load_test.sh` tests the load script
- `./cost_test.sh` tests the cost list, `./recovery_test.sh` tests the recovery calculation
- The real certificate and its key are saved in `~/.seatops`, outside the repo. If that file is lost, `up` asks Let's Encrypt for a new one
- `terraform fmt -recursive` and `gitleaks dir .` before a commit
- Trivy security scan, from WSL because Windows Smart App Control blocks it: `docker run --rm -v "$PWD:/src:ro" -w /src aquasec/trivy:0.77.0 fs --scanners misconfig,secret --severity MEDIUM,HIGH,CRITICAL --skip-dirs '**/.terraform' /src`

Never touch `alertsense-rg`. Never put a certificate, private key, kubeconfig or any other secret in this repo.

## Results rules

- Every number in the docs comes from a committed file
- Result files are written by scripts and never edited by hand
- Keep failed and bad runs, and say why they were bad
- Each result file records the commit, the setup and the time

## Writing rules

- Plain language
- No em dashes or semicolons in prose
- No claim without a number or a link behind it
