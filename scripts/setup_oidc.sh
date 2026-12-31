#!/usr/bin/env bash
# Jednorazowa konfiguracja CI dla deploy.yml: konto pipeline'u, bucket na state,
# Workload Identity Federation, sekrety i zmienne w GitHubie oraz environment
# production. Uruchamia administrator, nie pipeline. Można powtarzać.
#
# Użycie (w katalogu repozytorium):
#   gcloud auth login && gh auth login
#   ./scripts/setup_oidc.sh <project_id> [ścieżka_do_klucza.pub]

set -euo pipefail

PROJECT_ID="${1:?Podaj project_id}"
KEY_FILE="${2:-$HOME/.ssh/id_ed25519.pub}"
REGION="europe-west1"
BUCKET="${PROJECT_ID}-tfstate"
PREFIX="one-click-deploy"
SA_NAME="github-one-click"
SA="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
POOL="github-pool"
# osobny provider: provider z innego repozytorium w tej puli zostaje bez zmian
PROVIDER="one-click-provider"

export CLOUDSDK_CORE_PROJECT="$PROJECT_ID"

# świeżo utworzone konto bywa przez chwilę niewidoczne dla IAM
retry() {
  local i
  for i in 1 2 3 4 5; do
    "$@" >/dev/null && return 0
    echo "    próba ${i}/5 nieudana, czekam 10 s..."
    sleep 10
  done
  echo "Nie udało się: $*" >&2
  return 1
}

# ── Sprawdzenie przed zmianami ────────────────────────────────────────────────
ORIGIN="$(git remote get-url origin)"
REPO="$(gh repo view "$ORIGIN" --json nameWithOwner --jq .nameWithOwner)"
if [[ "$(gh repo view "$ORIGIN" --json viewerPermission --jq .viewerPermission)" != "ADMIN" ]]; then
  echo "Nie jesteś administratorem ${REPO}." >&2
  exit 1
fi
if [[ ! -f "$KEY_FILE" ]]; then
  echo "Brak klucza $KEY_FILE. Utwórz go: ssh-keygen -t ed25519" >&2
  exit 1
fi
gcloud projects describe "$PROJECT_ID" >/dev/null

echo "Projekt GCP: ${PROJECT_ID}"
echo "Repo GitHub: ${REPO}"
read -r -p "Kontynuować? [t/N] " answer
[[ "$answer" == [tT] ]] || { echo "Przerwano."; exit 1; }

# ── GCP ───────────────────────────────────────────────────────────────────────
echo "==> API"
gcloud services enable \
  cloudresourcemanager.googleapis.com compute.googleapis.com iam.googleapis.com \
  iamcredentials.googleapis.com serviceusage.googleapis.com \
  storage.googleapis.com sts.googleapis.com

echo "==> Konto pipeline'u: ${SA}"
if ! gcloud iam service-accounts describe "$SA" >/dev/null 2>&1; then
  gcloud iam service-accounts create "$SA_NAME" --display-name="GitHub Actions one_click_deploy"
fi
for role in compute.admin storage.admin iam.serviceAccountAdmin \
  iam.serviceAccountUser serviceusage.serviceUsageAdmin; do
  echo "    roles/${role}"
  retry gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${SA}" --role="roles/${role}" --condition=None
done

echo "==> Bucket na state: gs://${BUCKET}"
if ! gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET}" \
    --location="$REGION" --uniform-bucket-level-access --public-access-prevention
fi
gcloud storage buckets update "gs://${BUCKET}" --versioning

echo "==> OIDC dla ${REPO}"
if ! gcloud iam workload-identity-pools describe "$POOL" --location=global >/dev/null 2>&1; then
  gcloud iam workload-identity-pools create "$POOL" --location=global
fi
action="create-oidc"
if gcloud iam workload-identity-pools providers describe "$PROVIDER" \
  --location=global --workload-identity-pool="$POOL" >/dev/null 2>&1; then
  action="update-oidc"
fi
gcloud iam workload-identity-pools providers "$action" "$PROVIDER" \
  --location=global --workload-identity-pool="$POOL" \
  --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository" \
  --attribute-condition="assertion.repository=='${REPO}'"

POOL_PATH="$(gcloud iam workload-identity-pools describe "$POOL" \
  --location=global --format='value(name)')"
retry gcloud iam service-accounts add-iam-policy-binding "$SA" \
  --role=roles/iam.workloadIdentityUser \
  --member="principalSet://iam.googleapis.com/${POOL_PATH}/attribute.repository/${REPO}"

# ── GitHub ────────────────────────────────────────────────────────────────────
echo "==> Sekrety i zmienne w ${REPO}"
gh secret set GCP_PROJECT_ID --repo "$REPO" --body "$PROJECT_ID"
gh secret set TF_STATE_BUCKET --repo "$REPO" --body "$BUCKET"
gh variable set TF_STATE_PREFIX --repo "$REPO" --body "$PREFIX"
gh secret set WIF_SERVICE_ACCOUNT --repo "$REPO" --body "$SA"
gh secret set WIF_PROVIDER --repo "$REPO" --body "${POOL_PATH}/providers/${PROVIDER}"
gh variable set SSH_PUBLIC_KEY --repo "$REPO" <"$KEY_FILE"

echo "==> Sekrety (Enter zostawia obecną wartość)"
for name in AIRFLOW_ADMIN_PASSWORD AIRFLOW_ANALYST_PASSWORD JUPYTERHUB_ADMIN_PASSWORD \
  JUPYTERHUB_ANALYST_PASSWORD GRAFANA_ADMIN_PASSWORD; do
  read -r -s -p "    ${name}: " value
  echo
  if [[ -n "$value" ]]; then
    printf '%s' "$value" | gh secret set "$name" --repo "$REPO"
  fi
done
secrets="$(gh secret list --repo "$REPO" --json name --jq '.[].name')"
if ! grep -qx PLAN_PASSPHRASE <<<"$secrets"; then
  openssl rand -base64 32 | tr -d '\n' | gh secret set PLAN_PASSPHRASE --repo "$REPO"
fi

echo "==> Environment production (zatwierdza: Ty, tylko gałąź main)"
USER_ID="$(gh api user --jq .id)"
gh api -X PUT "repos/${REPO}/environments/production" --input - >/dev/null <<JSON
{
  "reviewers": [{"type": "User", "id": ${USER_ID}}],
  "deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}
}
JSON
branches="$(gh api "repos/${REPO}/environments/production/deployment-branch-policies" \
  --jq '.branch_policies[].name')"
if ! grep -qx main <<<"$branches"; then
  gh api -X POST "repos/${REPO}/environments/production/deployment-branch-policies" \
    -f name=main >/dev/null
fi

echo "==> Gotowe: https://github.com/${REPO}/actions/workflows/deploy.yml"
