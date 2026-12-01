# Credentials Rotation Demo

Rotating database credentials end to end on AWS: a small PostgreSQL RDS instance, an application user whose password lives in AWS Secrets Manager, and an app on EKS that keeps working when that password changes. External Secrets syncs the secret into Kubernetes and Stakater Reloader restarts the app when it changes.

## What It Creates

OpenTofu:

- VPC module `6.9.0` (`terraform-aws-modules/vpc/aws`) in `eu-west-1` with two public, two private, and two isolated database subnets and one NAT Gateway
- RDS module `7.2.2` (`terraform-aws-modules/rds/aws`): PostgreSQL 18, `db.t4g.small`, 20 GiB gp3, single AZ, private, encrypted
- Master password managed by RDS in AWS Secrets Manager, with automatic rotation every 7 days (`rate(7 days)`)
- An empty Secrets Manager secret, `credentials-rotation/app-db`, for the application user; `demo.sh` writes its value
- EKS cluster from `daveopssh/platform` with two `t3.medium` managed nodes, External Secrets, External DNS, cert-manager, and their Pod Identity roles
- A `ClusterSecretStore` named `aws-secrets-manager` limited, through `external_secrets_manager_arns`, to the two database secrets
- [Stakater Reloader](https://github.com/stakater/Reloader) chart `2.2.21` from `https://stakater.github.io/stakater-charts`

`demo.sh`:

- A random password for the application user `app_user` (later `app_user_a`/`app_user_b`, see [Rotate](#rotate)), set in PostgreSQL and stored in Secrets Manager
- A fake `shop` database with an `orders` table (1000 random rows); the application user can connect to it and only read it, through the `app_readers` group role
- The `db-client` app in namespace `demo-app`, which queries the database every 5 seconds and logs the result

Neither password ever reaches the OpenTofu configuration or state: RDS generates the master password, and `demo.sh` generates the application password and writes it straight to PostgreSQL and Secrets Manager.

The database sits in isolated subnets and its security group only accepts port `5432` from the private subnets, where the EKS nodes and pods run. The optional platform add-ons (AWS Load Balancer Controller, Traefik, Karpenter, monitoring) are disabled because this demo does not need them.

## How It Works

Both flows end the same way: Secrets Manager → External Secrets → Kubernetes Secret → Reloader → new pod.

```text
                            Secrets Manager  credentials-rotation/app-db
                                   │ External Secrets, every 30s (or force-sync)
                                   ▼
                            Secret demo-app/app-db-credentials
                                   │ mounted at /etc/db-credentials
                                   ▼
                            Deployment db-client ◀── Reloader rolls it when the Secret changes
```

What differs is what happens in PostgreSQL, and in which order:

```text
rotate-unsafe:  ALTER ROLE app_user PASSWORD ...  ──▶ then write Secrets Manager
                (old pod fails to log in until the new pod is up)

rotate:         CREATE ROLE app_user_b ...        ──▶ write Secrets Manager ──▶ wait for the new pod
                                                      ──▶ DROP ROLE app_user (old)
                (both users are valid in the middle; the old pod keeps working)
```

All database privileges live on a `NOLOGIN` group role, `app_readers` (`CONNECT` on `shop`, `USAGE` on `public`, `SELECT` on all tables, plus default privileges for future tables). The login roles (`app_user`, `app_user_a`, `app_user_b`) are only members of it, so replacing a login role never touches the grants.

The app reads the mounted credentials once at startup, like an application that builds its connection pool on boot. That is why it needs Reloader: without a restart, it would keep using the old credentials.

## Layout

```text
main.tf, variables.tf, outputs.tf, tofu.tf   # VPC, RDS, EKS platform, Reloader, app secret
demo.sh                                      # up | rotate | rotate-unsafe | logs | down
k8s/db-bootstrap.yaml                        # Job (up, rotate-unsafe): database, app_readers group, user, password
k8s/db-rotate-prepare.yaml                   # Job (rotate): create the new login role next to the old one
k8s/db-rotate-cleanup.yaml                   # Job (rotate): wait for no sessions, then drop the old login role
k8s/app.yaml                                 # ExternalSecret + db-client Deployment
terraform.tfvars.example                     # Optional overrides
```

## Platform Module

The demo downloads `daveopssh/platform` from GitHub, pinned to commit `58df39cd042e14e73befbe706370827be094b0b4` for reproducible plans. Update the `ref` in `main.tf` only after reviewing a newer revision.

## Prerequisites

- OpenTofu `>=1.11.2`
- AWS CLI, kubectl, jq, and openssl (the AWS CLI is also used by the Helm provider to authenticate to EKS)
- An AWS CLI profile (no default: you must set `aws_profile`, for example `export TF_VAR_aws_profile=personal`, see [AWS profile](#aws-profile)) with permissions for VPC, EC2, EKS, RDS, Secrets Manager, KMS, IAM, Route53, SQS, and EKS Pod Identity
- Existing public Route53 hosted zone `demo.daveops.sh` (the platform module reads it at plan time)

This demo incurs charges for the EKS control plane, two managed nodes, the NAT Gateway, the RDS instance, and data transfer; as a rough guide, in the order of 0.25-0.30 USD per hour in `eu-west-1`. Destroy it when you finish recording.

## AWS profile

The `aws_profile` variable has no default, so you must set it (for example `export TF_VAR_aws_profile=personal`); otherwise OpenTofu prompts for it, or fails when run with `-input=false`. The profile drives the AWS provider, the `aws eks get-token` call the Helm provider uses, and every AWS CLI call in `demo.sh` (which reads it back from `tofu output`). Set it in one place with any of these:

```bash
# Option 1: environment variable (also applies to plan, apply, and destroy)
export TF_VAR_aws_profile=my-profile

# Option 2: flag on each OpenTofu command
tofu apply -target=module.vpc -target=module.platform.module.eks -var aws_profile=my-profile
tofu plan -var aws_profile=my-profile -out=demo.tfplan

# Option 3: ignored terraform.tfvars
echo 'aws_profile = "my-profile"' >> terraform.tfvars
```

`demo.sh` runs `tofu` without `-var` flags, so use Option 1 or 3 with it. `tofu apply demo.tfplan` takes no `-var` flags either, because the plan already contains the values it was created with.

For the AWS CLI commands you run by hand in this README, also export:

```bash
export AWS_PROFILE=my-profile   # same value as aws_profile
export AWS_REGION=eu-west-1
```

## Deploy

The EKS public API endpoint is open to `0.0.0.0/0` by default because this is a short-lived demo; it is still protected by IAM authentication. To restrict it to your current public IPv4 address:

```bash
export TF_VAR_allowed_cidr_blocks="[\"$(curl -fsS https://checkip.amazonaws.com)/32\"]"
```

You can also copy `terraform.tfvars.example` to an ignored `terraform.tfvars` and set it there.

Then run:

```bash
cd src/cloud/credentials-rotation
./demo.sh up
```

`up` does the following, asking for confirmation before each OpenTofu apply (`AUTO_APPROVE=1 ./demo.sh up` skips the prompts):

1. `tofu apply -target=module.vpc -target=module.platform.module.eks`, only when the cluster does not exist yet. The Helm provider needs a running cluster, so the VPC, database, and cluster come first. `module.vpc` is targeted explicitly because the NAT gateway, its Elastic IP, and the private route tables' default routes are not dependencies of EKS; without them the nodes have no egress and the node group hangs in CREATING.
2. `tofu apply` for everything else: platform add-ons and Reloader.
3. `aws eks update-kubeconfig` with a context named after the cluster.
4. Generates a random password for `app_user`, unless Secrets Manager already has one. Re-running `up` keeps the current user and password, even after rotations moved the app to `app_user_a` or `app_user_b`.
5. Runs `k8s/db-bootstrap.yaml` with the RDS master credentials to create the `shop` database, the `orders` table, the `app_readers` group role, and the application user (a member of `app_readers`), and to set the user's password. The Job runs inside the cluster because RDS is private. The master credentials go into a temporary Secret that is deleted right after the Job. It only ever uses the username stored in Secrets Manager, so re-running `up` never recreates a user that a rotation dropped.
6. Stores the application credentials (`host`, `port`, `dbname`, `username`, `password`) in Secrets Manager.
7. Deploys `k8s/app.yaml` and waits for the ExternalSecret and the Deployment to be ready.

The database takes roughly 10 minutes to be available and the cluster another 10-15. `APP_DB_NAME` and `APP_DB_USERNAME` override the database and user names on the first `up`.

To run OpenTofu by hand instead, use `tofu apply -target=module.vpc -target=module.platform.module.eks` followed by `tofu plan -out=demo.tfplan` and `tofu apply demo.tfplan`.

## Verify

Follow the app. `logs` re-attaches to the new pod every time Reloader replaces it:

```bash
./demo.sh logs
```

```text
[pod/db-client-7c9f.../db-client] starting: user=app_user db=shop host=credentials-rotation.xxxx.eu-west-1.rds.amazonaws.com password_sha256=49494632 interval=5s
[pod/db-client-7c9f.../db-client] 2026-11-27T18:07:34Z OK    password_sha256=49494632 | app_user | 1000 | customer-183 bought a keyboard for 444.34
```

`password_sha256` is the first 8 characters of the SHA-256 of the password in use, so you can follow a rotation without printing the password.

Inspect the objects involved:

```bash
kubectl get clustersecretstore aws-secrets-manager
kubectl -n demo-app get externalsecret,secret,deployment
aws secretsmanager describe-secret --secret-id credentials-rotation/app-db \
  --query '{LastChanged: LastChangedDate, Versions: VersionIdsToStages}'
```

## Rotate

Run both flows in a second terminal while `./demo.sh logs` is running in the first.

### Application user: single-user rotation (unsafe)

```bash
./demo.sh rotate-unsafe
```

This is the "bad version". It generates a new password, sets it on the user currently stored in Secrets Manager (whatever its name) with `ALTER ROLE` through the bootstrap Job, and only then writes it to Secrets Manager. In the logs you will see:

1. `OK` lines with the old fingerprint.
2. `ERROR ... password authentication failed`: PostgreSQL already has the new password, but the running pod still uses the old one.
3. Within 30 seconds External Secrets updates `app-db-credentials`, Reloader rolls the Deployment, and a new pod starts with the new fingerprint and logs `OK` again.

The error window lasts from the `ALTER ROLE` until the new pod is up: up to the 30 s refresh interval plus the pod restart. That gap is the problem with single-user rotation, and it makes a good discussion point for the video. To shorten it (not remove it), force an immediate sync right after `rotate-unsafe`:

```bash
kubectl -n demo-app annotate externalsecret app-db-credentials force-sync="$(date +%s)" --overwrite
```

### Application user: zero-downtime rotation (create new user first)

```bash
./demo.sh rotate
```

Instead of changing the password of the user in use, `rotate` creates a second user, moves the app over, and only then removes the first one. It alternates between `app_user_a` and `app_user_b` (the first rotation from the plain `app_user` goes to `app_user_a`):

1. Reads the current secret from Secrets Manager: old username and password fingerprint.
2. Picks the new username and generates a new password.
3. Runs the `db-rotate-prepare` Job: ensures the `app_readers` group and its grants, makes sure the old user is a member of it too (so a plain `app_user` that only had direct grants migrates safely), and creates the new login role in `app_readers`. A stale role with the new name is dropped first, only if it has no sessions. Nothing is dropped otherwise.
4. Writes the new username and password to Secrets Manager.
5. Forces an External Secrets sync (`force-sync` annotation) instead of waiting for the 30 s refresh.
6. Waits until `app-db-credentials` has the new username (only the `username` key is read), then until a pod logs `starting: user=<new>` followed by an `OK` line, then until `kubectl rollout status` completes. Each wait has a 180 s timeout.
7. Runs the `db-rotate-cleanup` Job: waits up to 120 s until `pg_stat_activity` has no session for the old user (terminating any left after that, and saying so), then runs `REASSIGN OWNED` and `DROP OWNED` for it in `shop` and `DROP ROLE` in `postgres`. It only prints counts.
8. Prints old user/fingerprint → new user/fingerprint and the seconds each phase took.

In the logs you will see the username switch with a new fingerprint and no `ERROR` lines:

```text
[pod/db-client-7c9f.../db-client] ... OK    password_sha256=49494632 | app_user | 1000 | customer-183 bought a keyboard for 444.34
[pod/db-client-7c9f.../db-client] ... OK    password_sha256=49494632 | app_user | 1000 | customer-17 bought a mouse for 25.10
[pod/db-client-5d2b.../db-client] starting: user=app_user_a db=shop host=credentials-rotation.xxxx.eu-west-1.rds.amazonaws.com password_sha256=b1c0d7e2 interval=5s
[pod/db-client-5d2b.../db-client] ... OK    password_sha256=b1c0d7e2 | app_user_a | 1000 | customer-96 bought a webcam for 83.00
```

Run it again and the app moves from `app_user_a` to `app_user_b`, then back.

Caveats, to be honest about what this does and does not do:

- Reloader does not resync connections. It rolls the Deployment, and the new pod reads the credentials at boot. The old pod keeps using the old user until it is replaced; the app opens a new connection every 5 s, so it needs the old user to stay valid until then.
- For a short window both the old and the new user are valid. That is the price of avoiding the error window.
- The old role is dropped only after the old pod is gone and `pg_stat_activity` has no sessions for it. Dropping it earlier would bring back the same errors as the unsafe flow.
- An application with a long-lived connection pool needs the same ordering: create the new user, make the application rebuild its pool (restart, or reload that re-reads the credentials), and only then drop the old user.
- If `rotate` fails after step 4, both roles may exist and Secrets Manager already points at the new one. Running `rotate` again targets the other name, which is the leftover old role: the prepare Job replaces it only if it has no sessions and refuses otherwise. In that case wait for the old pod to go away, or finish by hand with the cleanup Job.

### RDS master user

The master password is rotated by RDS itself, without a Lambda function; the app is not affected because it uses its own application user:

```bash
$(tofu output -raw rotate_secret_command)
```

`demo.sh` always reads the current master password from Secrets Manager, so `rotate` and `rotate-unsafe` keep working after a master rotation.

To connect as the master user from inside the cluster:

```bash
DB_JSON=$(aws secretsmanager get-secret-value --secret-id "$(tofu output -raw db_master_user_secret_arn)" \
  --query SecretString --output text)
kubectl run psql --rm -it --restart=Never --image=postgres:18.7-alpine \
  --env PGPASSWORD="$(jq -r .password <<<"$DB_JSON")" -- \
  psql -h "$(tofu output -raw db_address)" -U "$(jq -r .username <<<"$DB_JSON")" -d shop
```

## Teardown

```bash
./demo.sh down
```

`down` runs three steps:

1. Deletes the `demo-app` and `db-admin` namespaces while the cluster and External Secrets are still running.
2. Removes every `helm_release`, `kubectl_manifest`, and `kubernetes_*` resource (the platform add-ons and Reloader) from the OpenTofu state, and prints the list first. Otherwise `tofu destroy` tries to uninstall them through the Helm provider and fails when the cluster is gone or unreachable. The objects disappear with the cluster, and nothing in this demo creates AWS resources from inside Kubernetes (no load balancers, Karpenter nodes, or Ingress DNS records), so nothing is left behind.
3. Runs `tofu destroy`, which asks for confirmation.

If you destroy by hand, do step 2 yourself:

```bash
tofu state list | grep -E '(^|\.)(helm_release|kubectl_manifest|kubernetes_[a-z0-9_]+)\.' | grep -vE '(^|\.)data\.' | xargs -r tofu state rm
tofu destroy
```

The application secret is deleted without a recovery window, so the demo can be recreated right away; RDS removes its master secret together with the instance.

The RDS instance is created without a final snapshot and without deletion protection so the demo can be removed cleanly. Do not reuse this configuration for data you care about.
