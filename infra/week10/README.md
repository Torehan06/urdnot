# Week 10 lab runbook

Run from the repository root. Choose **one** target per exercise. Each root has
independent local state and a different DNS label. Running both doubles the VMs,
disks and public addresses.

## No-account check

Install Terraform 1.13.5 and run `scripts/check-terraform.sh`. It downloads
the locked providers, validates both configurations and runs Terraform's built-in
mock tests. It needs network access to the registry. There are no cloud credentials
or apply steps in the [workflow](../../.github/workflows/terraform.yml).

## Before a real run

Obtain approval for the target, account, region, cost and teardown window first.
Use an isolated sandbox account/project. A public DNS zone is optional: leave
`zone_name` (AWS) or `managed_zone` (GCP) unset and Terraform skips DNS.
With a zone, confirm there is no existing record at the chosen name. If the same parent domain is
used for both labs, delegate distinct subzones to the two DNS services. Two
independent authoritative zones with the same name will not combine.

| Target | Access and prerequisites | Defaults |
| --- | --- | --- |
| `aws` | Short-lived AWS profile with VPC, EC2, public SSM parameter read and, with a zone, Route 53 access. Check `aws sts get-caller-identity`. Use the zone domain as `zone_name`, or leave it unset. | Frankfurt, m7i-flex.large, 32 GiB gp3, Elastic IP, `urdnot-aws.<zone>` or the unresolvable `urdnot-aws.internal` |
| `gcp` | Application Default Credentials, billing, Compute Engine API enabled and, with a zone, the Cloud DNS API. Check the project ID and ADC identity. Use the zone resource name as `managed_zone`, or leave it unset. The project must permit instance metadata SSH keys and external IPs. | europe-west3-a, e2-standard-2, 32 GiB pd-balanced, static IPv4, `urdnot-gcp.<zone>` or the unresolvable `urdnot-gcp.internal` |

Use an OpenSSH public key with its matching private key in your SSH agent.
Use your current internet-facing IPv4 without a prefix. The reserved example
address will lock you out. The network allows TCP 22 from that single IP.
Keep keys, plans and state on an encrypted local disk with restricted permissions.
Back up state securely. Never share a plan, state or kubeconfig in a PR.

```sh
umask 077
cloud=aws                         # or gcp
root="infra/week10/$cloud"
cp -n "$root/terraform.tfvars.example" "$root/terraform.tfvars"
# Edit terraform.tfvars with the inputs above.
terraform -chdir="$root" init -lockfile=readonly
terraform -chdir="$root" plan -out=lab.tfplan
terraform -chdir="$root" show lab.tfplan
```

Review the plan, including all replacements. The next command **spends money**
and, with a zone, changes DNS. A saved plan skips the interactive approval prompt.

```sh
terraform -chdir="$root" apply lab.tfplan
host="$(terraform -chdir="$root" output -raw hostname)"
ip="$(terraform -chdir="$root" output -raw public_ip)"
echo "$host $ip"
dig +short "$host" A              # skip this without a zone
```

With a zone, wait for DNS to match the address. Always verify the SSH host key independently
through the provider's console before accepting it. Boot can take several minutes.
Check `sudo journalctl -u k3s` over SSH. For earlier failures check
`/var/log/cloud-init-output.log` on EC2 or `sudo journalctl -u google-startup-scripts`
on Compute Engine. An IP change on your laptop requires updating the firewall
input and reviewing another plan.

## Deploy through the tunnel

Keep a separate terminal running this tunnel, substituting the `public_ip` output.
Only localhost on the laptop can reach the forwarded port.

```sh
ssh -o ExitOnForwardFailure=yes -N -L 127.0.0.1:16443:127.0.0.1:6443 ubuntu@YOUR_IP
```

In the original shell, keep the kubeconfig isolated from your normal contexts.
The file grants full cluster access. Use a fresh per-cloud Secret, including a
hex database password. Keep the same password across upgrades of an existing PVC.

```sh
umask 077
mkdir -p infra/week10/local
export KUBECONFIG="$PWD/infra/week10/local/$cloud.yaml"
ssh "ubuntu@$ip" sudo cat /etc/rancher/k3s/k3s.yaml |
  sed 's/127.0.0.1:6443/127.0.0.1:16443/' > "$KUBECONFIG"
kubectl get nodes -o wide
kubectl -n kube-system rollout status deploy/traefik --timeout=5m
kubectl top nodes
values="infra/week10/local/$cloud-values.yaml"
if [ ! -e "$values" ]; then
  printf 'secrets:\n  postgresPassword: "%s"\n  clanSecret: "%s"\n' \
    "$(openssl rand -hex 24)" "$(openssl rand -hex 24)" > "$values"
fi
printf 'ingress:\n  host: "%s"\n' "$host" > "infra/week10/local/$cloud-host.yaml"
# Use a published Week 9 or later tag and its matching manifest digest from GHCR.
export VALUES_EXTRA="$values infra/week10/local/$cloud-host.yaml"
unset HELM_KUBECONTEXT KUBE_CONTEXT NAMESPACE IMAGE_REPOSITORY
scripts/deploy.sh staging "${TAG:?set the published tag}" "${DIGEST:?set its sha256 digest}"
kubectl -n urdnot-staging get pods,hpa,pvc,ingress
kubectl -n kube-system port-forward svc/traefik 18080:80
```

From another terminal, replace YOUR_HOST with the `hostname` output and expect
200 from both `/healthz` and `/readyz`. The Host header selects the Ingress.
The encrypted SSH tunnel protects the connection across the internet.

```sh
curl -fsS -H 'Host: YOUR_HOST' http://127.0.0.1:18080/readyz
curl -fsS -H 'Host: YOUR_HOST' http://127.0.0.1:18080/healthz
```

Stop the port-forward with Ctrl-C. For a full functional check, port-forward
`svc/urdnot-api 18000:80` in `urdnot-staging` and run `scripts/smoke-test.sh`
with `BASE_URL=http://127.0.0.1:18000` and the matching `CLAN_SECRET` exported.
This creates test records. Check `terraform -chdir="$root" plan` for drift.

## End the lab

Stop port-forwards and SSH, unset KUBECONFIG and VALUES_EXTRA, and securely
retire the copied cluster credentials. Back up any data you need first.
The boot disk holds **all** Kubernetes state, Postgres and Redis data.
Stopping the VM can leave billable disks and IPs. With explicit teardown
approval, review `terraform -chdir="$root" plan -destroy`, then use
`terraform -chdir="$root" destroy` with its confirmation prompt. Check
`terraform -chdir="$root" state list` and the provider console for residual
resources and charges. Repeat for each root you actually applied. Keep the
existing delegated zone under its original owner's control.
