#!/usr/bin/env bash
# One-time setup that lets .github/workflows/deploy.yml deploy site/ with no stored key
# (Workload Identity Federation): GitHub vouches for each workflow run, and Google Cloud
# accepts that from this repository's main branch only, in exchange for a short-lived
# token of a service account that can write the site's folder in the bucket.
#
# Run it in Cloud Shell (https://shell.cloud.google.com), signed in as an owner of the
# project that owns the bucket:
#
#   bash setup_github_deploy.sh
#
# Safe to run again: what already exists is kept. It ends by printing the two values the
# workflow needs; neither is a secret.
#
# To undo, delete the pool and the service account it creates:
#   gcloud iam workload-identity-pools delete github-ilhasdepedra --location global
#   gcloud iam service-accounts delete ilhasdepedra-deploy@PROJECT.iam.gserviceaccount.com
set -euo pipefail

BUCKET=ecotono-data
PREFIX=site/ilhasdepedra      # the only part of the bucket the deploy can write
REPO=ecotonoxyz/ilhasdepedra
REPO_ID=1337182564            # $REPO's numeric id on GitHub: unlike its name, never reused
POOL=github-ilhasdepedra
PROVIDER=github
SA_NAME=ilhasdepedra-deploy

step() { printf '\n== %s\n' "$*"; }
# IAM can take a few seconds to see a service account that was just created
retry() {
  for _ in 1 2 3 4 5; do
    "$@" && return
    echo "   (not ready yet, trying again in 10 s)"
    sleep 10
  done
  "$@"
}

step "Project that owns gs://$BUCKET"
PROJECT_NUMBER=$(gcloud storage buckets describe "gs://$BUCKET" --raw --format='value(projectNumber)')
PROJECT=$(gcloud projects describe "$PROJECT_NUMBER" --format='value(projectId)')
SA="$SA_NAME@$PROJECT.iam.gserviceaccount.com"
echo "   $PROJECT ($PROJECT_NUMBER)"

step "APIs"
gcloud services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  --project "$PROJECT"

step "Service account $SA"
gcloud iam service-accounts describe "$SA" --project "$PROJECT" >/dev/null 2>&1 ||
  gcloud iam service-accounts create "$SA_NAME" --project "$PROJECT" \
    --display-name "GitHub deploy: ilhasdepedra" \
    --description "Copies site/ of github.com/$REPO to gs://$BUCKET/$PREFIX (.github/workflows/deploy.yml)"

step "Workload identity pool $POOL"
gcloud iam workload-identity-pools describe "$POOL" --project "$PROJECT" --location global \
  >/dev/null 2>&1 ||
  gcloud iam workload-identity-pools create "$POOL" --project "$PROJECT" --location global \
    --display-name "GitHub: ilhasdepedra"

step "Provider $PROVIDER: accepts runs of $REPO on main, nothing else"
provider=(
  "$PROVIDER" --project "$PROJECT" --location global --workload-identity-pool "$POOL"
  --display-name "GitHub Actions"
  --issuer-uri https://token.actions.githubusercontent.com
  --attribute-mapping "google.subject=assertion.sub,attribute.repository_id=assertion.repository_id,attribute.ref=assertion.ref"
  --attribute-condition "assertion.repository_id == '$REPO_ID' && assertion.ref == 'refs/heads/main'"
)
if gcloud iam workload-identity-pools providers describe "$PROVIDER" --project "$PROJECT" \
     --location global --workload-identity-pool "$POOL" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers update-oidc "${provider[@]}"
else
  gcloud iam workload-identity-pools providers create-oidc "${provider[@]}"
fi

step "Letting those runs act as $SA"
retry gcloud iam service-accounts add-iam-policy-binding "$SA" --project "$PROJECT" \
  --role roles/iam.workloadIdentityUser --condition=None \
  --member "principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/$POOL/attribute.repository_id/$REPO_ID" \
  >/dev/null

step "What $SA may do in gs://$BUCKET"
ubla=$(gcloud storage buckets describe "gs://$BUCKET" --format='value(uniform_bucket_level_access)')
if [[ ${ubla,,} == true ]]; then
  # Listing can't be limited to a folder: it may list the bucket (names, not contents),
  # and read, write and delete objects only under $PREFIX.
  retry gcloud storage buckets add-iam-policy-binding "gs://$BUCKET" \
    --member "serviceAccount:$SA" --role roles/storage.legacyBucketReader >/dev/null
  gcloud storage buckets add-iam-policy-binding "gs://$BUCKET" \
    --member "serviceAccount:$SA" --role roles/storage.objectUser \
    --condition "title=only $PREFIX,expression=resource.name.startsWith(\"projects/_/buckets/$BUCKET/objects/$PREFIX\")" \
    >/dev/null
  scope="only gs://$BUCKET/$PREFIX"
else
  # Without uniform bucket-level access a permission can't be limited to a folder.
  retry gcloud storage buckets add-iam-policy-binding "gs://$BUCKET" \
    --member "serviceAccount:$SA" --role roles/storage.objectUser >/dev/null
  scope="all of gs://$BUCKET (its fine-grained access control can't narrow that to $PREFIX)"
fi
echo "   it can write $scope"

cat <<EOF

Done. The workflow's two values (neither is a secret):

  workload_identity_provider: projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/$POOL/providers/$PROVIDER
  service_account: $SA

  (it can write $scope)
EOF
