#!/bin/bash
# Data safety tests for git-remote-sqlite.
# Each test runs in its own directory. Every one covers a way a push could lose
# or refuse data. Where git has a matching behavior, a bare repo is the reference.

set -euo pipefail

[ $# -gt 0 ] && export PATH="$(cd "$(dirname "$1")" && pwd):$PATH"

TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT

export GIT_CONFIG_GLOBAL="$TEST_DIR/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name "Test User"
git config --global user.email "test@example.com"
git config --global init.defaultBranch main
git config --global commit.gpgsign false
git config --global tag.gpgsign false
git config --global protocol.file.allow always

die() { echo "  $1"; exit 1; }
ref() { git ls-remote "$1" "$2" | cut -f1; }

# commit <file> <content>
commit() { echo "$2" >"$1"; git add "$1"; git commit -qm "$1 $2"; }

# Two clones of the same database, where `mine` has pushed since `theirs` cloned.
# Leaves us in `theirs`, with its own unpushed commit.
diverge() {
  git init -q mine; cd mine; commit a 1; git push -q "$URL" main
  git clone -q -b main "$URL" ../theirs
  commit mine 1; git push -q "$URL" main; MINE=$(git rev-parse HEAD)
  cd ../theirs; commit theirs 1
}

# Clone and check every object is present and intact.
assert_clones() {
  git clone -q --mirror "$URL" "$PWD/../roundtrip.git" || die "clone failed"
  git -C ../roundtrip.git fsck --full --strict >/dev/null 2>&1 || die "clone is incomplete"
  diff <(git show-ref | grep -v refs/remotes) <(git -C ../roundtrip.git show-ref) || die "refs differ"
}

# --

test_default_branch_is_kept() {
  git init -q -b trunk r; cd r; commit a 1; git branch other
  git push -q "$URL" other trunk || die "push failed"
  [ "$(git ls-remote --symref "$URL" HEAD | sed -n 1p | cut -f1)" = "ref: refs/heads/trunk" ] || die "trunk isn't the default"
  git clone -q "$URL" ../clone 2>err || die "clone failed"
  [ -e ../clone/a ] || die "clone has no files"
  # Someone else's checked out branch doesn't change it
  git checkout -q other; commit b 1; git push -q "$URL" other
  git ls-remote --symref "$URL" HEAD | grep -q "refs/heads/trunk" || die "a later push changed the default"
  # Unless the default is gone
  git push -q "$URL" :trunk
  git ls-remote --symref "$URL" HEAD | grep -q "refs/heads/other" || die "default is still a deleted branch"
}

test_stale_push_is_rejected() {
  diverge
  if git push "$URL" main 2>err; then die "stale push was accepted"; fi
  grep -q "fetch first" err || die "expected 'fetch first': $(cat err)"
  [ "$(ref "$URL" refs/heads/main)" = "$MINE" ] || die "stale push replaced main"
}

test_non_fast_forward_is_rejected() {
  diverge
  git fetch -q
  if git push "$URL" main 2>err; then die "non-fast-forward was accepted"; fi
  [ "$(ref "$URL" refs/heads/main)" = "$MINE" ] || die "main was replaced"
  git push -q -f "$URL" main
  [ "$(ref "$URL" refs/heads/main)" = "$(git rev-parse HEAD)" ] || die "force push had no effect"
}

# git compares refs before it talks to us, so talk to the helper directly to land
# between its check and its push.
test_lease_is_checked_at_write_time() {
  diverge
  stale=$(git rev-parse HEAD~1)
  printf 'option cas refs/heads/main:%s\npush refs/heads/main:refs/heads/main\n\n' "$stale" |
    GIT_DIR=.git git-remote-sqlite origin "$URL" >out
  grep -q "error refs/heads/main stale info" out || die "stale lease was accepted: $(cat out)"
  [ "$(ref "$URL" refs/heads/main)" = "$MINE" ] || die "stale lease replaced main"
  git fetch -q
  git push -q --force-with-lease origin main || die "valid lease was rejected"
  git push -q origin main:refs/heads/é; git fetch -q
  git push -q --force-with-lease origin main~1:refs/heads/é || die "valid lease on é was rejected"
}

test_every_rejection_is_reported() {
  diverge
  git branch new
  if git push "$URL" main new 2>err; then die "push reported success"; fi
  grep -q "rejected.*main" err || die "main's rejection wasn't reported: $(cat err)"
  [ "$(ref "$URL" refs/heads/main)" = "$MINE" ] || die "main was replaced"
  [ -n "$(ref "$URL" refs/heads/new)" ] || die "new wasn't pushed"
}

test_atomic_push_is_all_or_nothing() {
  diverge
  git branch new
  if git push --atomic "$URL" main new 2>err; then die "push reported success"; fi
  [ -z "$(ref "$URL" refs/heads/new)" ] || die "new was pushed on its own"
  # `new` sorts after `main`, so check a rejection that comes last too
  git branch early
  if git push --atomic "$URL" early main 2>err; then die "push reported success"; fi
  [ -z "$(ref "$URL" refs/heads/early)" ] || die "early was pushed on its own"
}

test_dry_run_writes_nothing() {
  git init -q r; cd r; commit a 1; git push -q "$URL" main; was=$(git rev-parse HEAD)
  commit a 2
  git push -q --dry-run "$URL" main
  [ "$(ref "$URL" refs/heads/main)" = "$was" ] || die "dry run moved main"
}

test_existing_tag_is_not_moved() {
  git init -q r; cd r; commit a 1; git tag v1; git push -q "$URL" main v1; was=$(git rev-parse v1)
  commit a 2; git tag -f v1 >/dev/null
  if git push "$URL" v1 2>err; then die "tag was moved without force"; fi
  [ "$(ref "$URL" refs/tags/v1)" = "$was" ] || die "tag was moved"
  git push -q -f "$URL" v1
  [ "$(ref "$URL" refs/tags/v1)" = "$(git rev-parse v1)" ] || die "force push had no effect"
}

test_empty_objects_round_trip() {
  git init -q r; cd r
  git commit -q --allow-empty -m "empty tree"
  touch .gitkeep; git add .; git commit -qm "empty blob"
  git push -q "$URL" main
  assert_clones
}

test_annotated_tags_round_trip() {
  git init -q r; cd r; commit a 1
  git tag -a v1 -m v1
  git tag -a nested -m nested v1
  git tag -a tree -m tree 'HEAD^{tree}'
  git tag -a blob -m blob HEAD:a
  git push -q "$URL" main --tags
  assert_clones
}

test_submodules_round_trip() {
  git init -q sub; (cd sub; commit z 1)
  git init -q r; cd r; commit a 1
  git submodule --quiet add "$PWD/../sub" sub; git commit -qm submodule
  git push -q "$URL" main || die "push failed"
  assert_clones
}

test_delete() {
  git init -q r; cd r; commit a 1; git tag v1; git branch gone
  git push -q "$URL" main gone v1
  git push -q "$URL" :gone || die "deleting a branch failed"
  git push -q --delete "$URL" v1 || die "deleting a tag failed"
  [ "$(git ls-remote "$URL" 'refs/*' | cut -f2)" = refs/heads/main ] || die "wrong refs left"
  git branch -D gone >/dev/null; git tag -d v1 >/dev/null
  assert_clones
}

test_conflicting_ref_names_are_rejected() {
  git init -q r; cd r; commit a 1
  git push -q "$URL" main
  if git push "$URL" main:refs/heads/main/sub 2>err; then die "main/sub was accepted beside main"; fi
  assert_clones
}

test_incomplete_history_is_rejected() {
  git init -q r; cd r; commit a 1; commit a 2; commit a 3
  git clone -q --depth 1 "file://$PWD" ../shallow; cd ../shallow
  if git push "$URL" main 2>err; then die "shallow history was accepted"; fi
  [ -z "$(ref "$URL" refs/heads/main)" ] || die "main points at incomplete history"
  # Fine once the database has the rest
  git -C ../r push -q "$URL" main
  commit a 4; git push -q "$URL" main || die "complete push from a shallow clone failed"
  cd ../r; git pull -q "$URL" main
  assert_clones
}

test_missing_objects_are_reported() {
  git init -q r; cd r; commit a 1; commit b 1
  rm -f ".git/objects/$(git rev-parse HEAD:a | sed 's|^..|&/|')"
  if git push "$URL" main 2>err; then die "push with a missing object was accepted"; fi
  [ -z "$(ref "$URL" refs/heads/main)" ] || die "main points at missing objects"
}

test_push_by_revision() {
  git init -q r; cd r; commit a 1; commit a 2
  # git exits 0 when the helper's answer makes no sense, so check the ref too
  git push -q "$URL" HEAD~1:refs/heads/main || die "HEAD~1 failed"
  [ "$(ref "$URL" refs/heads/main)" = "$(git rev-parse HEAD~1)" ] || die "HEAD~1 wasn't pushed"
  git push -q "$URL" ':/a 1:refs/heads/search' || die "search failed"
  [ "$(ref "$URL" refs/heads/search)" = "$(git rev-parse HEAD~1)" ] || die "search wasn't pushed"
  git branch search HEAD~1
  git push -q "$URL" "$(git rev-parse HEAD):refs/heads/main" || die "raw sha failed"
  assert_clones
}

test_fetch_ignores_stray_objects() {
  git init -q r; cd r; commit a 1; git push -q "$URL" main
  git clone -q -b main "$URL" ../clone
  commit a 2; commit b 1; git push -q "$URL" main
  # As if an earlier fetch stopped after writing the newest commit and its tree
  for object in HEAD 'HEAD^{tree}' HEAD~1; do
    git cat-file "$(git cat-file -t "$object")" "$object" |
      git -C ../clone hash-object -w -t "$(git cat-file -t "$object")" --stdin >/dev/null
  done
  cd ../clone; git pull -q || die "fetch failed"
  git fsck --full >/dev/null 2>&1 || die "clone is incomplete"
  [ "$(cat b)" = 1 ] || die "wrong content"
}

test_fetch_follows_tags_and_merges() {
  git init -q r; cd r; commit a 1; git push -q "$URL" main
  git clone -q -b main "$URL" ../clone
  git checkout -q -b side; mkdir -p d/e; echo 1 >d/e/f; git add d; git commit -qm side
  git checkout -q main; commit a 2; git merge -q -m merge side; git tag -a v1 -m v1
  git push -q "$URL" main v1
  cd ../clone; git pull -q; [ "$(cat d/e/f)" = 1 ] || die "merged file is missing"
  [ "$(git cat-file -t v1)" = tag ] || die "tag wasn't followed"
  git fsck --full >/dev/null 2>&1 || die "clone is incomplete"
}

test_big_fetch_is_one_pack() {
  git init -q r; cd r; commit a 1; git push -q "$URL" main
  git clone -q -b main "$URL" ../clone
  for i in $(seq 150); do echo "$i" >"f$i"; done; git add .; git commit -qm many
  git push -q "$URL" main
  cd ../clone; git pull -q
  [ "$(ls .git/objects/pack/*.pack | wc -l)" -eq 1 ] || die "expected one pack"
  git fsck --full --strict >/dev/null 2>&1 || die "clone is damaged"
  [ "$(cat f150)" = 150 ] || die "wrong content"
}

test_damaged_object_is_not_fetched() {
  git init -q r; cd r; commit a 1; for i in $(seq 150); do echo "$i" >"f$i"; done
  git add .; git commit -qm many; git push -q "$URL" main
  sqlite3 "${URL#sqlite://}" "UPDATE git_objects SET data = 'wrong' WHERE sha = '$(git rev-parse HEAD:f9)'"
  if git clone -q "$URL" ../clone 2>err; then die "clone accepted a damaged object"; fi
}

test_wrong_content_is_not_fetched() {
  git init -q r; cd r; for i in $(seq 150); do echo "$i" >"f$i"; done
  git add .; git commit -qm many; git push -q "$URL" main
  sqlite3 "${URL#sqlite://}" "UPDATE git_objects SET data = (SELECT data FROM git_objects
    WHERE sha = '$(git rev-parse HEAD:f8)'), base_id = NULL WHERE sha = '$(git rev-parse HEAD:f9)'"
  if git clone -q "$URL" ../clone 2>err; then die "clone accepted the wrong content"; fi
}

test_old_database_is_left_alone() {
  git init -q r; cd r; commit a 1; db="${URL#sqlite://}"
  sqlite3 "$db" "CREATE TABLE git_objects (sha TEXT PRIMARY KEY, type TEXT NOT NULL, data BLOB NOT NULL)"
  cp "$db" ../before
  if git push -q "$URL" main 2>err; then die "push to an old database succeeded"; fi
  grep -q "older version" err || die "expected an explanation: $(cat err)"
  cmp "$db" ../before || die "old database was changed"
}

# Each push of a small edit adds a delta, so make sure they stay small and don't chain forever
test_small_edits_stay_small() {
  git init -q r; cd r; db="${URL#sqlite://}"
  for i in $(seq 4000); do echo "$i $RANDOM"; done >big; git add big; git commit -qm big
  git push -q "$URL" main; before=$(sqlite3 "$db" "SELECT sum(length(data)) FROM git_objects")
  for i in $(seq 110); do
    sed "$((i * 30))s/\$/ edited/" big >new; mv new big; git commit -qam "$i"; git push -q "$URL" main
  done
  after=$(sqlite3 "$db" "SELECT sum(length(data)) FROM git_objects")
  [ "$after" -lt $((before * 4)) ] || die "grew from $before to $after bytes"
  longest=$(sqlite3 "$db" "WITH RECURSIVE chain (id, n) AS (
      SELECT id, 0 FROM git_objects WHERE base_id IS NULL
      UNION ALL SELECT o.id, n + 1 FROM chain JOIN git_objects o ON o.base_id = chain.id)
    SELECT max(n) FROM chain")
  [ "$longest" -le 100 ] || die "a chain has $longest deltas"
  assert_clones
}

# A push or fetch of one commit shouldn't touch the rest of the history
test_work_does_not_grow_with_history() {
  git init -q r; cd r; for i in $(seq 60); do commit a "$i"; done; git push -q "$URL" main
  git clone -q -b main "$URL" ../clone
  commit a new
  GIT_REMOTE_SQLITE_STATS="$PWD/../push" git push -q "$URL" main
  GIT_REMOTE_SQLITE_STATS="$PWD/../fetch" git -C ../clone fetch -q
  for f in ../push ../fetch; do
    n=$(tr -c '0-9\n' ' ' <"$f" | awk '{for (i = 1; i <= NF; i++) n += $i} END {print n}')
    [ "$n" -lt 30 ] || die "touched $n objects: $(cat "$f")"
  done
}

# --

failed=0
tests=$(declare -F | awk '$3 ~ /^test_/ {print $3}')
pids=()
for t in $tests; do
  mkdir "$TEST_DIR/$t"
  # Not run inside an `if`, which would turn off `set -e` for the whole test
  (cd "$TEST_DIR/$t"; URL="sqlite://$PWD/repo.db"; trap - EXIT; "$t") >"$TEST_DIR/$t.log" 2>&1 &
  pids+=($!)
done
i=0
for t in $tests; do
  pid=${pids[$i]}; i=$((i + 1)) # macOS has bash 3, without associative arrays
  if wait "$pid"; then
    echo "✓ $t"
  else
    echo "✗ $t"; tail -8 "$TEST_DIR/$t.log" | cut -c1-200; failed=$((failed + 1))
  fi
done
[ "$failed" = 0 ] || { echo "$failed failed"; exit 1; }
