#!/usr/bin/env bash
set -euo pipefail

# A deploy dispatched just after a merge can reach this step before GitHub
# even lists the push-triggered build. Never select the old Latest in that gap.
for attempt in {1..30}; do
  state=$(gh run list --repo "$GITHUB_REPOSITORY" --workflow build-release.yml \
    --branch main --commit "$GITHUB_SHA" --limit 1 --json status,conclusion \
    --jq 'if length == 0 then "missing" elif .[0].status == "completed" then .[0].conclusion else .[0].status end')

  case "$state" in
    success) exit 0 ;;
    missing)
      # GitHub can expire the run record for an already published release.
      if tag=$(gh release view --repo "$GITHUB_REPOSITORY" --json tagName --jq '.tagName'); then
        coverage=$(gh api "repos/$GITHUB_REPOSITORY/compare/$GITHUB_SHA...$tag" --jq '.status')
        case "$coverage" in identical|ahead) exit 0 ;; esac
      fi
      ;;
    queued|requested|waiting|pending|in_progress) ;;
    *)
      echo "::error::Build & Release for $GITHUB_SHA ended with status '$state'. Check the build before deploying."
      exit 1
      ;;
  esac

  echo "Waiting for Build & Release for $GITHUB_SHA ($state)"
  if (( attempt < 30 )); then sleep 10; fi
done

echo "::error::Timed out waiting for Build & Release for $GITHUB_SHA. Retry after publication or select a published version explicitly."
exit 1
