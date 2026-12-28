# SeatOps

## How to run things

Run from Git Bash on Windows, signed in with `az login`.

- `./seatops.sh plan` shows what would change
- `./seatops.sh up` creates everything. Run it again when the home IP changes, and it updates the firewall
- `./seatops.sh down` destroys everything except the state storage
- `./seatops.sh status` lists what is running and its cost per hour
- `./seatops.sh ssh 1` opens a shell on node 1 (also 2 and 3)
- `./cost_test.sh` tests the cost list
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
