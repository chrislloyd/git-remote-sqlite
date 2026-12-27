#!/bin/sh
# Check that a built program runs with nothing but git installed.
#   sh src/smoke.sh <directory with git-remote-sqlite>
set -eu

PATH="$(cd "$1" && pwd):/usr/bin:/bin"
export PATH GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@example.com GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@example.com

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"

git init -q one
cd one
git checkout -q -b trunk
i=0
while [ $i -lt 20 ]; do
  i=$((i + 1))
  echo "$i" >>numbers
  git add numbers
  git commit -q -m "$i"
done
git tag -a v1 -m v1
git push -q "sqlite://$dir/repo.db" trunk v1

git clone -q "sqlite://$dir/repo.db" ../two
cd ../two
cmp numbers ../one/numbers
git fsck --full --strict
[ "$(git rev-parse HEAD v1)" = "$(git -C ../one rev-parse HEAD v1)" ]

echo more >>numbers
git commit -q -a -m more
git push -q
git -C ../one pull -q --ff-only "sqlite://$dir/repo.db" trunk
cmp numbers ../one/numbers
echo "works with $(git --version)"
