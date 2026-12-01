#!/usr/bin/env bash
# Driver for the credentials rotation demo.
#
#   ./demo.sh up             Apply the infrastructure, create the app database user with
#                            a random password (stored in PostgreSQL and Secrets
#                            Manager) and deploy the demo app.
#   ./demo.sh rotate         Zero-downtime rotation (create the new user first): create
#                            app_user_a/app_user_b with a new password, publish it in
#                            Secrets Manager, wait until External Secrets and Reloader
#                            have moved the app over, then drop the old user.
#   ./demo.sh rotate-unsafe  Single-user rotation (the "bad version"): change the
#                            password of the current user in PostgreSQL, then publish
#                            it. The app fails to log in until Reloader replaces the pod.
#   ./demo.sh logs           Follow the app logs across restarts.
#   ./demo.sh down           Delete the demo workloads and destroy the infrastructure.
#
# Set the AWS profile and other inputs with TF_VAR_* variables or terraform.tfvars
# (see README.md). AUTO_APPROVE=1 skips the OpenTofu confirmation prompts.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

APP_DB_NAME="${APP_DB_NAME:-shop}"
APP_DB_USERNAME="${APP_DB_USERNAME:-app_user}"
APP_USER_A="app_user_a"
APP_USER_B="app_user_b"
APP_NAMESPACE="demo-app"
ADMIN_NAMESPACE="db-admin"

TOFU_APPLY_ARGS=()
if [[ "${AUTO_APPROVE:-0}" == "1" ]]; then
  TOFU_APPLY_ARGS+=(-auto-approve)
fi

KUBE_CONTEXT=""

log() { printf '\n==> %s\n' "$*" >&2; }
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage() {
  # Print the header comment of this file.
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
}

require_tools() {
  local tool
  for tool in tofu aws kubectl jq openssl; do
    command -v "$tool" >/dev/null 2>&1 || die "'$tool' is required but was not found in PATH"
  done
}

k() { kubectl --context "$KUBE_CONTEXT" "$@"; }

# Remove the temporary Secret holding the master credentials, whatever happens.
cleanup() {
  if [[ -n "$KUBE_CONTEXT" ]]; then
    k -n "$ADMIN_NAMESPACE" delete secret db-bootstrap --ignore-not-found >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

################################################################################
# OpenTofu
################################################################################

cluster_exists() {
  # grep without -q reads all input, so tofu never gets SIGPIPE under pipefail.
  tofu state list 2>/dev/null | grep -F 'module.platform.module.eks.aws_eks_cluster.this' >/dev/null
}

tofu_apply() {
  log "Initializing OpenTofu"
  tofu init -input=false

  if ! cluster_exists; then
    # The Helm provider needs a running cluster, so create it first.
    # module.vpc is targeted explicitly: the NAT gateway, its Elastic IP and the
    # private route tables' default routes are not dependencies of EKS, so
    # targeting only EKS leaves the nodes without egress and the node group
    # hangs in CREATING until it times out.
    log "Creating VPC, RDS and EKS cluster (phase 1/2)"
    tofu apply ${TOFU_APPLY_ARGS[@]+"${TOFU_APPLY_ARGS[@]}"} -target=module.vpc -target=module.platform.module.eks
  fi

  log "Applying everything else: platform add-ons and Reloader (phase 2/2)"
  tofu apply ${TOFU_APPLY_ARGS[@]+"${TOFU_APPLY_ARGS[@]}"}
}

load_outputs() {
  local outputs
  outputs="$(tofu output -json)"
  [[ "$(jq -r 'has("cluster_name")' <<<"$outputs")" == "true" ]] ||
    die "no OpenTofu outputs found; run './demo.sh up' first"

  AWS_PROFILE="$(jq -r '.aws_profile.value' <<<"$outputs")"
  AWS_REGION="$(jq -r '.aws_region.value' <<<"$outputs")"
  export AWS_PROFILE AWS_REGION

  CLUSTER_NAME="$(jq -r '.cluster_name.value' <<<"$outputs")"
  DB_ADDRESS="$(jq -r '.db_address.value' <<<"$outputs")"
  DB_PORT="$(jq -r '.db_port.value' <<<"$outputs")"
  MASTER_SECRET_ARN="$(jq -r '.db_master_user_secret_arn.value' <<<"$outputs")"
  APP_SECRET_ARN="$(jq -r '.app_db_secret_arn.value' <<<"$outputs")"
  APP_SECRET_NAME="$(jq -r '.app_db_secret_name.value' <<<"$outputs")"
}

configure_kubectl() {
  log "Configuring kubectl context '$CLUSTER_NAME'"
  aws eks update-kubeconfig --name "$CLUSTER_NAME" --alias "$CLUSTER_NAME" >/dev/null
  KUBE_CONTEXT="$CLUSTER_NAME"
}

################################################################################
# Application credentials
################################################################################

generate_password() {
  # Hex only: safe in SQL, URLs and shells, 192 bits of entropy.
  openssl rand -hex 24
}

fingerprint() {
  printf '%s' "$1" | openssl dgst -sha256 -r | cut -c1-8
}

app_secret_has_value() {
  local current
  current="$(aws secretsmanager list-secret-version-ids --secret-id "$APP_SECRET_ARN" \
    --query 'length(Versions[?contains(VersionStages, `AWSCURRENT`)])' --output text)"
  [[ "$current" != "0" ]]
}

read_app_secret() {
  aws secretsmanager get-secret-value --secret-id "$APP_SECRET_ARN" \
    --query SecretString --output text
}

# Prints the JSON document stored in Secrets Manager: $1 is the password, $2 the
# optional username (default: APP_DB_USERNAME). The password travels through the
# environment, never through command-line arguments.
app_credentials_json() {
  local username="${2:-$APP_DB_USERNAME}"
  APP_PASSWORD="$1" jq -n \
    --arg host "$DB_ADDRESS" \
    --arg port "$DB_PORT" \
    --arg dbname "$APP_DB_NAME" \
    --arg username "$username" \
    '{host: $host, port: $port, dbname: $dbname, username: $username, password: env.APP_PASSWORD}'
}

store_app_secret() {
  local version
  version="$(printf '%s' "$1" | aws secretsmanager put-secret-value \
    --secret-id "$APP_SECRET_ARN" --secret-string file:///dev/stdin \
    --query VersionId --output text)"
  log "Stored credentials in Secrets Manager '$APP_SECRET_NAME' (version $version)"
}

wait_for_job() {
  local namespace="$1" name="$2" deadline=$((SECONDS + 360)) succeeded failed
  while ((SECONDS < deadline)); do
    succeeded="$(k -n "$namespace" get job "$name" -o jsonpath='{.status.succeeded}')"
    failed="$(k -n "$namespace" get job "$name" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}')"
    [[ "$succeeded" == "1" ]] && return 0
    [[ "$failed" == "True" ]] && return 1
    sleep 5
  done
  return 1
}

# Runs a one-shot Job from $2 inside the cluster (RDS is private). The Job reads its
# input from the temporary `db-bootstrap` Secret: the RDS master credentials plus
# the keys of the JSON object in $3 (string values only). The Secret is created
# with `create` instead of `apply`, because apply would copy the values into the
# last-applied-configuration annotation, and it is deleted afterwards (and by the
# EXIT trap if anything fails).
run_db_job() {
  local name="$1" manifest="$2" extra_json="$3" master_json

  master_json="$(aws secretsmanager get-secret-value --secret-id "$MASTER_SECRET_ARN" \
    --query SecretString --output text)"

  log "Running the '$name' Job"
  k create namespace "$ADMIN_NAMESPACE" --dry-run=client -o yaml | k apply -f - >/dev/null
  k -n "$ADMIN_NAMESPACE" delete job "$name" --ignore-not-found --wait >/dev/null

  k -n "$ADMIN_NAMESPACE" delete secret db-bootstrap --ignore-not-found >/dev/null
  printf '%s' "$master_json" | EXTRA_JSON="$extra_json" jq \
    --arg namespace "$ADMIN_NAMESPACE" '
    (env.EXTRA_JSON | fromjson) as $extra
    | {
        apiVersion: "v1",
        kind: "Secret",
        type: "Opaque",
        metadata: {name: "db-bootstrap", namespace: $namespace},
        stringData: ({MASTER_USERNAME: .username, MASTER_PASSWORD: .password} + $extra)
      }' | k create -f - >/dev/null

  k apply -f "$manifest" >/dev/null

  if ! wait_for_job "$ADMIN_NAMESPACE" "$name"; then
    k -n "$ADMIN_NAMESPACE" logs "job/$name" --all-containers >&2 || true
    die "Job '$name' failed or timed out"
  fi
  k -n "$ADMIN_NAMESPACE" logs "job/$name"

  k -n "$ADMIN_NAMESPACE" delete job "$name" --ignore-not-found >/dev/null
  k -n "$ADMIN_NAMESPACE" delete secret db-bootstrap --ignore-not-found >/dev/null
}

# Runs k8s/db-bootstrap.yaml to create the app database and user (idempotent), and
# to set the password of the user named in the credentials JSON ($1).
run_db_bootstrap() {
  local extra_json
  extra_json="$(jq '{
      DB_HOST: .host,
      DB_PORT: .port,
      APP_USERNAME: .username,
      APP_PASSWORD: .password,
      APP_DBNAME: .dbname
    }' <<<"$1")"
  run_db_job db-bootstrap k8s/db-bootstrap.yaml "$extra_json"
}

# Waits until the Kubernetes Secret has username $1. Only the `username` key is
# read, never the password.
wait_for_secret_username() {
  local expected="$1" deadline=$((SECONDS + 180)) current
  while ((SECONDS < deadline)); do
    current="$(k -n "$APP_NAMESPACE" get secret app-db-credentials \
      -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || true)"
    [[ "$current" == "$expected" ]] && return 0
    sleep 3
  done
  die "Secret app-db-credentials did not get username '$expected' within 180s (is External Secrets syncing?)"
}

# Waits until a db-client pod started with user $1 and logged at least one OK line.
wait_for_pod_with_user() {
  local expected="$1" deadline=$((SECONDS + 180)) pod pod_logs
  while ((SECONDS < deadline)); do
    while read -r pod; do
      [[ -n "$pod" ]] || continue
      pod_logs="$(k -n "$APP_NAMESPACE" logs "$pod" 2>/dev/null || true)"
      if grep -F "starting: user=$expected " <<<"$pod_logs" >/dev/null &&
        grep -E '^[^ ]+ OK +password_sha256=' <<<"$pod_logs" >/dev/null; then
        return 0
      fi
    done < <(k -n "$APP_NAMESPACE" get pods -l app=db-client \
      -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)
    sleep 3
  done
  die "no db-client pod logged 'starting: user=$expected' followed by an OK line within 180s (did Reloader roll the Deployment?)"
}

deploy_app() {
  log "Deploying the demo app"
  sed "s|__APP_SECRET_NAME__|$APP_SECRET_NAME|" k8s/app.yaml | k apply -f -
  k -n "$APP_NAMESPACE" wait --for=condition=Ready externalsecret/app-db-credentials --timeout=180s
  k -n "$APP_NAMESPACE" rollout status deployment/db-client --timeout=300s
}

################################################################################
# Commands
################################################################################

cmd_up() {
  local app_json password

  tofu_apply
  load_outputs
  configure_kubectl

  if app_secret_has_value; then
    # Re-running `up` keeps the current user and password (whichever user the last
    # rotation left in Secrets Manager); use `rotate` to change them.
    log "Reusing the existing app credentials from Secrets Manager"
    app_json="$(read_app_secret)"
    run_db_bootstrap "$app_json"
  else
    log "Generating credentials for database user '$APP_DB_USERNAME'"
    password="$(generate_password)"
    app_json="$(app_credentials_json "$password")"
    run_db_bootstrap "$app_json"
    store_app_secret "$app_json"
    printf 'password_sha256=%s\n' "$(fingerprint "$password")"
  fi

  deploy_app

  log "Done"
  cat <<EOF
Follow the app logs:                 ./demo.sh logs
Rotate the app user, zero downtime:  ./demo.sh rotate
Rotate the app password, unsafe:     ./demo.sh rotate-unsafe
Rotate the RDS master:               $(tofu output -raw rotate_secret_command)
EOF
}

# The "bad version": change the password of the user currently in Secrets Manager.
cmd_rotate_unsafe() {
  local old_json old_user new_json password

  load_outputs
  configure_kubectl
  app_secret_has_value || die "no app credentials yet; run './demo.sh up' first"

  old_json="$(read_app_secret)"
  old_user="$(jq -er '.username' <<<"$old_json")" || die "the app secret has no username"
  password="$(generate_password)"
  new_json="$(app_credentials_json "$password" "$old_user")"

  log "Rotating password of '$old_user' in place: $(fingerprint "$(jq -r .password <<<"$old_json")") -> $(fingerprint "$password")"

  # 1. Set the new password in PostgreSQL; running pods start failing to log in.
  run_db_bootstrap "$new_json"
  # 2. Publish it in Secrets Manager. External Secrets syncs it within 30s and
  #    Reloader rolls the Deployment, so the new pod logs in again.
  store_app_secret "$new_json"

  log "Rotation done. Watch the app fail and recover with: ./demo.sh logs"
}

# Zero-downtime rotation: create the new user first, move the app over, and drop
# the old user only when nothing uses it anymore.
cmd_rotate() {
  local old_json old_user old_fp new_user new_json password new_fp extra_json
  local t0 t_prepare t_publish t_rollout t_cleanup

  load_outputs
  configure_kubectl
  app_secret_has_value || die "no app credentials yet; run './demo.sh up' first"

  # a. Current credentials.
  old_json="$(read_app_secret)"
  old_user="$(jq -er '.username' <<<"$old_json")" || die "the app secret has no username"
  old_fp="$(fingerprint "$(jq -r .password <<<"$old_json")")"

  # b. Alternate between app_user_a and app_user_b; a plain app_user becomes app_user_a.
  if [[ "$old_user" == "$APP_USER_A" ]]; then
    new_user="$APP_USER_B"
  else
    new_user="$APP_USER_A"
  fi
  password="$(generate_password)"
  new_fp="$(fingerprint "$password")"
  new_json="$(app_credentials_json "$password" "$new_user")"

  log "Rotating the app user: $old_user ($old_fp) -> $new_user ($new_fp)"
  t0=$SECONDS

  # c. Create the new login role next to the old one. Nothing is dropped yet.
  extra_json="$(jq --arg old "$old_user" '{
      DB_HOST: .host,
      DB_PORT: .port,
      APP_DBNAME: .dbname,
      OLD_USERNAME: $old,
      NEW_USERNAME: .username,
      NEW_PASSWORD: .password
    }' <<<"$new_json")"
  run_db_job db-rotate-prepare k8s/db-rotate-prepare.yaml "$extra_json"
  t_prepare=$SECONDS

  # d. Publish the new credentials, e. and do not wait for the 30s refresh.
  store_app_secret "$new_json"
  k -n "$APP_NAMESPACE" annotate externalsecret app-db-credentials \
    force-sync="$(date +%s)" --overwrite >/dev/null

  # f. Wait for the Secret, then for Reloader to roll the Deployment.
  log "Waiting for External Secrets to sync username '$new_user'"
  wait_for_secret_username "$new_user"
  t_publish=$SECONDS

  log "Waiting for a db-client pod running as '$new_user'"
  wait_for_pod_with_user "$new_user"
  k -n "$APP_NAMESPACE" rollout status deployment/db-client --timeout=180s ||
    die "db-client rollout did not finish within 180s"
  t_rollout=$SECONDS

  # g. Drop the old role once nothing uses it.
  extra_json="$(jq --arg old "$old_user" '{
      DB_HOST: .host,
      DB_PORT: .port,
      APP_DBNAME: .dbname,
      OLD_USERNAME: $old,
      NEW_USERNAME: .username
    }' <<<"$new_json")"
  run_db_job db-rotate-cleanup k8s/db-rotate-cleanup.yaml "$extra_json"
  t_cleanup=$SECONDS

  # h. Summary.
  log "Rotation complete: $old_user ($old_fp) -> $new_user ($new_fp)"
  {
    printf '  create new role:          %3ss\n' "$((t_prepare - t0))"
    printf '  publish + secret sync:    %3ss\n' "$((t_publish - t_prepare))"
    printf '  pod rollout:              %3ss\n' "$((t_rollout - t_publish))"
    printf '  drop old role:            %3ss\n' "$((t_cleanup - t_rollout))"
    printf '  total:                    %3ss\n' "$((t_cleanup - t0))"
  } >&2
}

cmd_logs() {
  local pod
  load_outputs
  KUBE_CONTEXT="$CLUSTER_NAME"

  # Re-attach to the newest pod whenever Reloader replaces the current one.
  while true; do
    pod="$(k -n "$APP_NAMESPACE" get pods -l app=db-client \
      --field-selector=status.phase=Running --sort-by=.metadata.creationTimestamp \
      -o jsonpath='{.items[-1:].metadata.name}')"
    if [[ -n "$pod" ]]; then
      k -n "$APP_NAMESPACE" logs -f --prefix "pod/$pod" || true
    fi
    sleep 2
  done
}

cmd_down() {
  # Remove the workloads first when the cluster is still there.
  if [[ "$(tofu output -json 2>/dev/null | jq -r 'has("cluster_name")')" == "true" ]]; then
    load_outputs
    if configure_kubectl; then
      log "Deleting demo workloads"
      k delete namespace "$APP_NAMESPACE" "$ADMIN_NAMESPACE" --ignore-not-found --wait --timeout=180s || true
    fi
  fi

  forget_kubernetes_resources

  log "Destroying the infrastructure"
  tofu destroy ${TOFU_APPLY_ARGS[@]+"${TOFU_APPLY_ARGS[@]}"}
}

# Removes Helm releases and Kubernetes objects from the OpenTofu state, so
# `tofu destroy` does not try to uninstall them through the Helm provider: that
# fails once the cluster or its controllers are going away, or when the provider
# cannot reach the cluster at all. The objects disappear with the cluster, and
# none of the controllers in this demo creates AWS resources (no load balancers,
# Karpenter nodes or Ingress-driven DNS records) that would be left behind.
forget_kubernetes_resources() {
  local addresses=()

  # Managed resources only; data sources do not block a destroy.
  mapfile -t addresses < <(
    tofu state list 2>/dev/null |
      grep -E '(^|\.)(helm_release|kubectl_manifest|kubernetes_[a-z0-9_]+)\.' |
      grep -vE '(^|\.)data\.' || true
  )

  if ((${#addresses[@]} == 0)); then
    log "No Helm or Kubernetes resources in the OpenTofu state"
    return 0
  fi

  log "Removing Helm and Kubernetes resources from the OpenTofu state"
  printf '  %s\n' "${addresses[@]}" >&2
  tofu state rm "${addresses[@]}"
}

main() {
  local command="${1:-}"
  case "$command" in
    up | rotate | rotate-unsafe | logs | down) require_tools ;;
  esac

  case "$command" in
    up) cmd_up ;;
    rotate) cmd_rotate ;;
    rotate-unsafe) cmd_rotate_unsafe ;;
    logs) cmd_logs ;;
    down) cmd_down ;;
    -h | --help | help | "") usage ;;
    *)
      usage >&2
      exit 1
      ;;
  esac
}

main "$@"
