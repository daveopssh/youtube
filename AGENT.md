# AGENT.md

Guidance for AI coding agents working in this repository.

## What this project is

This repo holds the **source code for the demos shown on the DaveOps YouTube
channel** (https://www.youtube.com/@DaveOps). Each demo backs a single video
tutorial on DevOps topics: infrastructure as code, Kubernetes/EKS, cloud, and AI
applied to DevOps.

It is **not** a single application. It is a collection of independent,
self-contained demos grouped by topic. Viewers clone the repo, `cd` into one
demo, and follow that demo's `README.md` to reproduce what the video shows.

## Layout

```text
.
├── README.md                    # Channel index (Spanish): lists every section and demo
├── AGENT.md                     # This file
└── src/
    ├── terraform/               # Infrastructure as code demos
    │   ├── README.md            # Section index
    │   └── gha-runners/         # Self-hosted GitHub Actions runners on AWS
    ├── k8s/                     # Kubernetes / EKS demos
    │   ├── README.md
    │   └── platform/            # EKS platform via tf-eks-platform + Nginx on Karpenter Spot
    ├── cloud/                   # Cloud / AWS demos
    │   ├── README.md
    │   └── credentials-rotation/ # RDS PostgreSQL + Secrets Manager + External Secrets + Reloader on EKS
    └── ai/                      # Placeholder section (no demos yet)
        └── README.md
```

### Current demos

| Demo | Path | Summary |
|------|------|---------|
| gha-runners | `src/terraform/gha-runners/` | Uses `github-aws-runners/terraform-aws-github-runner` to run ephemeral Spot GitHub Actions runners on AWS (API Gateway, Lambda, SSM, S3, EC2). Region `eu-central-1`. Helper scripts in `scripts/` publish the Lambda zips and set SSM parameters. |
| platform | `src/k8s/platform/` | OpenTofu demo of the `daveopssh/tf-eks-platform` module (pinned by commit). Creates a VPC and EKS cluster in `eu-west-1`, installs add-ons (External Secrets, External DNS, cert-manager, AWS LB Controller, Traefik, Karpenter, kube-prometheus-stack) and deploys the local Helm chart in `app/` serving Nginx at `https://nginx.demo.daveops.sh`. Tear down with `destroy.sh`, not a plain `tofu destroy`. |
| credentials-rotation | `src/cloud/credentials-rotation/` | OpenTofu creates a VPC (`terraform-aws-modules/vpc` 6.9.0), a `db.t4g.small` PostgreSQL 18 instance (`terraform-aws-modules/rds` 7.2.2) whose master password RDS manages and rotates in Secrets Manager, an empty Secrets Manager secret for the app user, an EKS cluster from `daveopssh/platform` (pinned by commit; External Secrets limited to the two DB secrets) and Stakater Reloader. `demo.sh up` applies (two phases), generates the app user's password, runs `k8s/db-bootstrap.yaml` in the cluster to create the `shop` DB and user, stores the credentials in Secrets Manager and deploys `k8s/app.yaml` (ExternalSecret + a `psql` loop). `demo.sh rotate` changes the app password; `demo.sh down` deletes the demo namespaces, removes Helm/Kubernetes resources from state and destroys. Passwords never go into OpenTofu state. Region `eu-west-1`; `allowed_cidr_blocks` defaults to `0.0.0.0/0` at the user's explicit request (short-lived demo). |

## Tooling

- **OpenTofu** (`tofu`) is the primary IaC tool; Terraform-compatible HCL.
  `src/k8s/platform` requires OpenTofu `>= 1.11.2`.
- AWS provider `~> 6.0`. Demos assume an AWS CLI profile named `personal`.
- Kubernetes demos also need `aws`, `helm`, `kubectl` and `jq`; `src/cloud/credentials-rotation` also needs `openssl`.
- Shell scripts use `bash` with `set -Eeuo pipefail`.

Standard workflow inside a demo directory:

```bash
tofu init
tofu fmt -check -recursive
tofu validate
tofu plan -out=demo.tfplan
tofu show demo.tfplan
tofu apply demo.tfplan
```

## Conventions

- **Each demo is self-contained.** Its own providers, variables, outputs,
  scripts and `README.md`. Do not introduce shared modules or cross-demo
  dependencies.
- **Pin versions.** Modules and providers use explicit versions (or a commit
  `ref` for git sources) so plans are reproducible for viewers.
- **Keep docs in sync.** When adding or changing a demo, update three places:
  the demo's `README.md`, the section `src/<section>/README.md`, and the
  tables plus tree in the root `README.md`.
- **Language.** Repo-level and section READMEs are written in **Spanish** (the
  channel's audience). Match the language already used in the file you edit.
  Code, identifiers and code comments are in English.
- **New section or demo:** create `src/<section>/<demo>/` with a `README.md`
  covering what it creates, prerequisites, deploy, verify and teardown steps,
  and an estimated cost warning when it provisions paid resources.

## Safety

- These demos provision **real, billable AWS resources** (EKS, NAT Gateway,
  NLB, EC2, Lambda...). Never run `tofu apply`, `tofu destroy`, `destroy.sh`
  or the scripts under `scripts/` without explicit approval from the user.
  `init`, `fmt`, and `validate` are safe.
- Never commit secrets or state. `.gitignore` excludes `*.tfstate*`,
  `*.tfvars`, `.terraform/` and override files; keep it that way. GitHub App
  keys and webhook secrets go into SSM via the scripts, never into code.
- Don't widen network allowlists (e.g. the EKS public API CIDR) to
  `0.0.0.0/0` unless the user explicitly asks.
