#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=scripts/lab_state.sh
source "$root/scripts/lab_state.sh"
project=${GCP_PROJECT:?Set GCP_PROJECT to your lab project ID.}
region=${GCP_REGION:-us-central1}
name=${LAB_NAME:?Set LAB_NAME to a unique day16- name.}
action=${1:-}
release=${2:-v1}
settings_file=${ENV_FILE:-$root/.env}
key_store=${GCP_KEY_STORE:-secret}
account="$name@$project.iam.gserviceaccount.com"
secret="$name-llm-api-key"
registry="$region-docker.pkg.dev"
image="$registry/$project/$name/chatbot"
env_dir=''

[[ $name =~ ^day16-[a-z0-9][a-z0-9-]{0,22}[a-z0-9]$ ]] || { echo "Invalid LAB_NAME." >&2; exit 2; }
[[ $project =~ ^[a-z0-9][a-z0-9-]+$ && $region =~ ^[a-z0-9-]+$ ]] || { echo "Invalid GCP_PROJECT or GCP_REGION." >&2; exit 2; }
[[ $release =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,60}$ ]] || { echo "Invalid release tag." >&2; exit 2; }
[[ $key_store == secret || $key_store == env ]] || { echo "Use GCP_KEY_STORE=secret or env." >&2; exit 2; }

if [[ $action == deploy || $action == deploy-tf ]]; then
  settings=$(python3 "$root/app/read_key.py" "$settings_file" --settings)
  read -r provider model <<< "$settings"
fi

gc() {
  gcloud --quiet --project "$project" "$@"
}

service() {
  gc run services "$@" --region "$region"
}

load_cli_state() {
  receipt="$root/gcp/.states/cli/$project/$region/$name.owner"
  load_lab_owner "$receipt" "$action"
}

resource_state() {
  local resource=$1 format=$2 expected=$3 result
  shift 3
  if result=$("$@" "--format=value($format)" 2>&1); then
    # Some describe commands print notes (e.g. "Encryption: ...") to stderr; compare only the last line.
    result=${result##*$'\n'}
    result=${result%$'\r'}
    [[ $result == "$expected" ]] || { echo "$resource belongs to another lab run. Check LAB_NAME and the checkout." >&2; return 1; }
    printf 'present\n'
  elif [[ $result == "ERROR: (gcloud."*".describe) NOT_FOUND:"* ||
          $result == "ERROR: (gcloud.run.services.describe) Cannot find service [$name]" ]]; then
    printf 'missing\n'
  else
    printf '%s\n' "$result" >&2
    return 1
  fi
}

check_cli_resources() {
  run_state=$(resource_state "Cloud Run service $name" metadata.labels.day16_owner "$owner" service describe "$name")
  repo_state=$(resource_state "Artifact Registry repository $name" labels.day16_owner "$owner" \
    gc artifacts repositories describe "$name" --location "$region")
  account_state=$(resource_state "Service account $account" description "day16-owner:$owner" \
    gc iam service-accounts describe "$account")
  secret_state=missing
  if [[ -f $receipt.secret || ( $action == deploy && $key_store == secret ) ]]; then
    secret_state=$(resource_state "Secret $secret" labels.day16_owner "$owner" gc secrets describe "$secret")
  fi
}

image_digest() {
  local digest
  digest=$(gc artifacts docker images describe "$image:$release" \
    --format='value(image_summary.digest)' 2>/dev/null || true)
  if [[ -z $digest ]]; then
    gc auth print-access-token | docker login --username oauth2accesstoken --password-stdin "$registry" >&2 || return
    docker buildx build --platform linux/amd64 --provenance=false --push \
      --tag "$image:$release" "$root/app" >&2 || return
    digest=$(gc artifacts docker images describe "$image:$release" --format='value(image_summary.digest)') || return
  fi
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "Could not determine image digest." >&2; exit 1; }
  printf '%s\n' "$digest"
}

deploy() {
  local digest
  local -a key_flags

  load_cli_state
  if [[ ${GCP_ENABLE_APIS:-1} == 1 ]]; then
    gc services enable artifactregistry.googleapis.com run.googleapis.com iam.googleapis.com
    if [[ $key_store == secret ]]; then
      gc services enable secretmanager.googleapis.com
    fi
  fi
  check_cli_resources
  if [[ $repo_state == missing ]]; then
    gc artifacts repositories create "$name" --location "$region" \
      --repository-format=docker --immutable-tags --labels="course=day16,day16_owner=$owner"
  fi
  if [[ $account_state == missing ]]; then
    gc iam service-accounts create "$name" --display-name "Day 16 chatbot $name" \
      --description "day16-owner:$owner"
  fi

  digest=$(image_digest)

  if [[ $key_store == secret ]]; then
    touch "$receipt.secret"
    if [[ $secret_state == missing ]]; then
      gc secrets create "$secret" --replication-policy=automatic --labels="course=day16,day16_owner=$owner"
    fi
    gc secrets add-iam-policy-binding "$secret" \
      --member "serviceAccount:$account" --role roles/secretmanager.secretAccessor >/dev/null
    local version
    version=$(secret_version)
    key_flags=(--set-env-vars "APP_VERSION=$release,LLM_PROVIDER=$provider,LLM_MODEL=$model"
      --set-secrets "LLM_API_KEY=$secret:$version")
  else
    umask 077
    env_dir=$(mktemp -d -t day16-env)
    local env_file="$env_dir/vars.yaml"
    trap 'rm -f "$env_dir/vars.yaml"; rmdir "$env_dir"' EXIT
    python3 "$root/app/read_key.py" "$settings_file" |
      python3 -c 'import json,sys; json.dump({"APP_VERSION":sys.argv[1],"LLM_PROVIDER":sys.argv[2],"LLM_MODEL":sys.argv[3],"LLM_API_KEY":sys.stdin.read()}, sys.stdout)' \
        "$release" "$provider" "$model" > "$env_file"
    key_flags=(--env-vars-file "$env_file" --clear-secrets)
  fi

  gc run deploy "$name" --region "$region" --image "$image@$digest" \
    --service-account "$account" --no-allow-unauthenticated --invoker-iam-check \
    --ingress all --default-url --port 8080 \
    --min-instances 0 --max-instances 1 --concurrency 4 --cpu 1 --memory 512Mi --timeout 60 \
    --startup-probe 'httpGet.path=/ready,httpGet.port=8080,periodSeconds=5,timeoutSeconds=2,failureThreshold=6' \
    --labels "course=day16,day16_owner=$owner" "${key_flags[@]}"
  printf 'Deployed %s (%s).\n' "$release" "$digest"
}

secret_version() {
  local version=${GCP_SECRET_VERSION:-}
  if [[ -z $version ]]; then
    version=$(python3 "$root/app/read_key.py" "$settings_file" |
      gc secrets versions add "$secret" --data-file=- --format='value(name.basename())') || return
  fi
  [[ $version =~ ^[1-9][0-9]*$ ]] || { echo "Could not determine Secret Manager version." >&2; return 1; }
  printf '%s\n' "$version"
}

terraform_lab() {
  local state digest version token
  state="$root/gcp/terraform/.states/$project/$region/$name.tfstate"
  if [[ $action == destroy-tf && ! -f $state ]]; then
    echo "No Terraform state for this Google Cloud lab. Check the original checkout, project, Region and LAB_NAME." >&2
    return 1
  fi

  mkdir -p "$(dirname "$state")"
  token=$(gc auth print-access-token)
  export GOOGLE_OAUTH_ACCESS_TOKEN="$token"
  export TF_VAR_project_id="$project" TF_VAR_region="$region" TF_VAR_lab_name="$name"
  export TF_VAR_llm_provider="${provider:-openai}" TF_VAR_llm_model="${model:-gpt-4.1-mini}"
  export TF_VAR_enable_project_services="${TF_VAR_enable_project_services:-false}"
  terraform -chdir="$root/gcp/terraform" init -input=false -no-color
  if [[ $action == destroy-tf ]]; then
    TF_VAR_deployment=null terraform -chdir="$root/gcp/terraform" destroy \
      -state="$state" -auto-approve -input=false -no-color
    printf 'cleanup_ok lab=%s\n' "$name"
    return
  fi

  if [[ ! -s $state ]] ||
    ! terraform -chdir="$root/gcp/terraform" output -state="$state" -json image_name 2>/dev/null | jq -e 'type=="string" and length>0' >/dev/null; then
    python3 "$root/app/read_key.py" "$settings_file" >/dev/null
    TF_VAR_deployment=null terraform -chdir="$root/gcp/terraform" apply \
      -state="$state" -auto-approve -input=false -no-color
  fi
  secret=$(terraform -chdir="$root/gcp/terraform" output -state="$state" -raw secret_name)
  export TF_VAR_llm_secret_id="$secret"
  digest=$(image_digest)
  version=$(secret_version)

  TF_VAR_deployment=$(jq -nc --arg digest "$digest" --arg version "$version" --arg release "$release" \
    '{image_digest:$digest,secret_version:$version,release:$release}')
  export TF_VAR_deployment
  terraform -chdir="$root/gcp/terraform" apply -state="$state" -auto-approve -input=false -no-color
  printf 'Deployed %s (%s).\n' "$release" "$digest"
}

verify() {
  local url token
  url=$(service describe "$name" --format='value(status.url)')
  token=$(gc auth print-identity-token)
  DAY16_SERVICE_URL="$url" DAY16_ID_TOKEN="$token" DAY16_HEALTH_PATH=/ready python3 "$root/app/smoke.py"
}

case "$action" in
  deploy) deploy ;;
  deploy-tf|destroy-tf) terraform_lab ;;
  endpoint) service describe "$name" --format='value(status.url)' ;;
  verify) verify ;;
  proxy)
    sdk_root=$(gcloud info --format='value(installation.sdk_root)')
    PATH="$sdk_root/bin:$PATH" service proxy "$name" --port="${PROXY_PORT:-8080}"
    ;;
  logs) service logs read "$name" --freshness=30m --limit=30 ;;
  destroy)
    load_cli_state
    check_cli_resources
    if [[ $run_state == present ]]; then service delete "$name"; fi
    if [[ $secret_state == present ]]; then gc secrets delete "$secret"; fi
    if [[ $account_state == present ]]; then
      gc iam service-accounts delete "$account"
    fi
    if [[ $repo_state == present ]]; then
      gc artifacts repositories delete "$name" --location "$region"
    fi
    printf 'cleanup_ok lab=%s\n' "$name"
    ;;
  *) echo "Usage: gcp/lab.sh {deploy [release]|deploy-tf [release]|destroy-tf|endpoint|verify|proxy|logs|destroy}" >&2; exit 2 ;;
esac
