#!/usr/bin/env bash
# One-time setup that lets the deploy workflows of the ecótono sites publish site/ with no
# stored key (.github/workflows/deploy.yml in github.com/ecotonoxyz/ilhasdepedra and in
# github.com/ecotonoxyz/anomalias). It uses Workload Identity Federation: GitHub vouches
# for each workflow run, and Google Cloud accepts that from those repositories' main branch
# only, in exchange for a short-lived token of a service account that can write that
# site's folder in the bucket and no other.
#
# Run it in Cloud Shell (https://shell.cloud.google.com), signed in as an owner of the
# project that owns the bucket:
#
#   bash setup_github_deploy.sh
#
# Safe to run again: what already exists is kept, and a site added to SITES below is set up
# next to the others. It ends by printing the values the workflows need; none is a secret.
#
# To undo, delete the pool and the service accounts it creates:
#   gcloud iam workload-identity-pools delete github-ecotono --location global
#   gcloud iam service-accounts delete ilhasdepedra-deploy@PROJECT.iam.gserviceaccount.com
#   gcloud iam service-accounts delete anomalias-deploy@PROJECT.iam.gserviceaccount.com
set -euo pipefail
# never stop to ask: a question gcloud would put (which condition a new binding gets, say)
# is a bug here, and a wrong answer to it is worse than a stop
export CLOUDSDK_CORE_DISABLE_PROMPTS=1

BUCKET=ecotono-data
POOL=github-ecotono
PROVIDER=github
# One line per site: the GitHub repository; its numeric id (unlike its name, never reused);
# the only folder of the bucket its deploy can write; the service account it deploys as.
SITES=(
  "ecotonoxyz/ilhasdepedra 1337182564 site/ilhasdepedra ilhasdepedra-deploy"
  "ecotonoxyz/anomalias    1354829586 site/anomalias    anomalias-deploy"
)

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
echo "   $PROJECT ($PROJECT_NUMBER)"

step "APIs"
gcloud services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  --project "$PROJECT"

step "Workload identity pool $POOL"
gcloud iam workload-identity-pools describe "$POOL" --project "$PROJECT" --location global \
  >/dev/null 2>&1 ||
  gcloud iam workload-identity-pools create "$POOL" --project "$PROJECT" --location global \
    --display-name "GitHub: ecotono sites"

ids=()
for site in "${SITES[@]}"; do
  read -r _ id _ _ <<<"$site"
  ids+=("'$id'")
done
step "Provider $PROVIDER: accepts runs of those repositories on main, nothing else"
provider=(
  "$PROVIDER" --project "$PROJECT" --location global --workload-identity-pool "$POOL"
  --display-name "GitHub Actions"
  --issuer-uri https://token.actions.githubusercontent.com
  --attribute-mapping "google.subject=assertion.sub,attribute.repository_id=assertion.repository_id,attribute.ref=assertion.ref"
  --attribute-condition "assertion.repository_id in [$(IFS=,; echo "${ids[*]}")] && assertion.ref == 'refs/heads/main'"
)
if gcloud iam workload-identity-pools providers describe "$PROVIDER" --project "$PROJECT" \
     --location global --workload-identity-pool "$POOL" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers update-oidc "${provider[@]}"
else
  gcloud iam workload-identity-pools providers create-oidc "${provider[@]}"
fi

ubla=$(gcloud storage buckets describe "gs://$BUCKET" --format='value(uniform_bucket_level_access)')
report=()
for site in "${SITES[@]}"; do
  read -r repo id prefix sa_name <<<"$site"
  sa="$sa_name@$PROJECT.iam.gserviceaccount.com"

  step "$repo deploys as $sa"
  gcloud iam service-accounts describe "$sa" --project "$PROJECT" >/dev/null 2>&1 ||
    gcloud iam service-accounts create "$sa_name" --project "$PROJECT" \
      --display-name "GitHub deploy: ${repo#*/}" \
      --description "Copies site/ of github.com/$repo to gs://$BUCKET/$prefix (.github/workflows/deploy.yml)"
  # runs of this repository (and only this one) may act as it
  retry gcloud iam service-accounts add-iam-policy-binding "$sa" --project "$PROJECT" \
    --role roles/iam.workloadIdentityUser --condition=None \
    --member "principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/$POOL/attribute.repository_id/$id" \
    >/dev/null

  if [[ $(printf %s "$ubla" | tr '[:upper:]' '[:lower:]') == true ]]; then
    # Listing can't be limited to a folder: it may list the bucket (names, not contents),
    # and read, write and delete objects only under $prefix.
    retry gcloud storage buckets add-iam-policy-binding "gs://$BUCKET" \
      --member "serviceAccount:$sa" --role roles/storage.legacyBucketReader --condition=None \
      >/dev/null
    gcloud storage buckets add-iam-policy-binding "gs://$BUCKET" \
      --member "serviceAccount:$sa" --role roles/storage.objectUser \
      --condition "title=only $prefix,expression=resource.name.startsWith(\"projects/_/buckets/$BUCKET/objects/$prefix\")" \
      >/dev/null
    scope="only gs://$BUCKET/$prefix"
  else
    # Without uniform bucket-level access a permission can't be limited to a folder.
    retry gcloud storage buckets add-iam-policy-binding "gs://$BUCKET" \
      --member "serviceAccount:$sa" --role roles/storage.objectUser --condition=None >/dev/null
    scope="all of gs://$BUCKET (its fine-grained access control can't narrow that to $prefix)"
  fi
  echo "   it can write $scope"
  report+=("  $repo" "    service_account: $sa" "    (it can write $scope)")
done

# an earlier version of this script made a pool for ilhasdepedra alone
if gcloud iam workload-identity-pools describe github-ilhasdepedra --project "$PROJECT" \
     --location global >/dev/null 2>&1; then
  printf '\n(The pool github-ilhasdepedra is no longer used: %s)\n' \
    "gcloud iam workload-identity-pools delete github-ilhasdepedra --location global --project $PROJECT"
fi

cat <<EOF

Done. The values for the workflows (none is a secret):

  workload_identity_provider: projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/$POOL/providers/$PROVIDER

$(printf '%s\n' "${report[@]}")
EOF
