#!/bin/sh
# Publishes site/ to the gh-pages branch (GitHub Pages serves that branch).
# No Actions workflow needed. Run from anywhere: site/deploy.sh
set -eu
REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO"
SHA=$(git subtree split --prefix site HEAD)
GH_TOKEN=$(gh auth token -u tirthjivani) git push -f origin "$SHA:refs/heads/gh-pages"
echo "Deployed site/ ($SHA) -> gh-pages. Live in ~1 min at https://tirthjivani.github.io/clacktile/"
