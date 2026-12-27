#!/usr/bin/env python3
"""Fuzz git-remote-sqlite against a bare git repository.

    fuzz.py <binary> [--seconds 50] [--seed N] [--jobs 4]

Several clones make random changes and send every push to both a database and a
bare repository. Git must report the same outcome for both, and both must end
up with the same refs and a complete history. A second mode has clones race
each other for one branch and checks that no accepted push goes missing.

Failures print a seed that replays them.
"""
import argparse, concurrent.futures, os, random, shutil, subprocess, sys, tempfile, time

ENV = {
    **{k: v for k, v in os.environ.items() if not k.startswith("GIT_")},
    "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C.UTF-8",
    "GIT_AUTHOR_DATE": "1700000000 +0000", "GIT_COMMITTER_DATE": "1700000000 +0000",
    "GIT_AUTHOR_NAME": "f", "GIT_AUTHOR_EMAIL": "f@example.com",
    "GIT_COMMITTER_NAME": "f", "GIT_COMMITTER_EMAIL": "f@example.com",
}
CONFIG = """[init]\n defaultBranch = main\n[commit]\n gpgsign = false\n[tag]\n gpgsign = false
[gc]\n auto = 0\n[maintenance]\n auto = false\n[core]\n fsync = none\n[advice]\n detachedHead = false\n"""


class Mismatch(Exception):
    pass


def git(cwd, *args, check=True, stdin=None, env=ENV):
    p = subprocess.run(["git", *args], cwd=cwd, env=env, input=stdin, capture_output=True, timeout=60)
    if check and p.returncode:
        raise Mismatch(f"git {' '.join(args)} failed ({p.returncode}): {p.stderr.decode(errors='replace')[-600:]}")
    return p


def out(cwd, *args, **kw):
    return git(cwd, *args, **kw).stdout.decode(errors="replace").strip()


def refs(url, cwd):
    return sorted(l for l in out(cwd, "ls-remote", url, "refs/*").splitlines() if "^{}" not in l)


def verify(dir, sql, bare):
    """Clone both sides whole and compare them"""
    a, b = f"{dir}/check-sql", f"{dir}/check-bare"
    git(dir, "clone", "-q", "--mirror", sql, a)
    git(dir, "clone", "-q", "--mirror", bare, b)
    if git(b, "fsck", "--full", check=False).returncode == 0:
        git(a, "fsck", "--full")
    if out(a, "show-ref", check=False) != out(b, "show-ref", check=False):
        raise Mismatch("clones have different refs")
    if out(a, "for-each-ref", "refs/heads") and not out(a, "ls-remote", sql, "HEAD"):
        raise Mismatch("there are branches, but no default one")
    x, y = (out(d, "rev-list", "--objects", "--all", "--no-object-names", check=False) for d in (a, b))
    if sorted(x.split()) != sorted(y.split()):
        raise Mismatch("clones have different objects")
    shutil.rmtree(a); shutil.rmtree(b)


class Differential:
    BRANCHES = ["main", "dev", "topic/a", "topic/b", "topic", "é"]
    TAGS = ["v1", "v2", "rel/1", "rel"]

    def __init__(self, seed, dir):
        self.r, self.dir, self.log = random.Random(seed), dir, []
        self.sql, self.bare = f"sqlite://{dir}/remote.db", f"file://{dir}/remote.git"
        git(dir, "init", "-q", "--bare", "remote.git")
        # The database picks another default branch when it's deleted
        git(f"{dir}/remote.git", "config", "receive.denyDeleteCurrent", "ignore")
        self.clones = [f"{dir}/c{i}" for i in range(3)]
        for c in self.clones:
            git(dir, "init", "-q", c)
            for name, url in (("sql", self.sql), ("bare", self.bare)):
                git(c, "remote", "add", name, url)
                git(c, "config", f"remote.{name}.tagOpt", "--no-tags")
                # The two can have different default branches
                git(c, "config", f"remote.{name}.followRemoteHEAD", "never")
        self.n = 0

    def rev(self, c, kinds="heads"):
        """A random commit-ish that exists in the clone"""
        found = out(c, "for-each-ref", "--format=%(refname)", f"refs/{kinds}", check=False).split()
        return self.r.choice(found) if found else None

    def commit(self, c, parents=None):
        """Build a commit with plumbing, so odd modes and names don't need a checkout"""
        r, self.n = self.r, self.n + 1
        env = {**ENV, "GIT_INDEX_FILE": f"{c}/.git/fuzz-index", "GIT_COMMITTER_DATE": f"{1700000000 + self.n} +0000"}
        if parents is None:
            branch = self.rev(c)
            parents = [branch] if branch and r.random() < .93 else []
        if parents:
            git(c, "read-tree", parents[0], env=env)
        else:
            git(c, "read-tree", "--empty", env=env)
        for _ in range(r.choice([0, 1, 1, 2, 4])):
            path = r.choice(["a", "b", "dir/a", "dir/deep/er", "empty", "sp ace", "ü", "x" * 80, "dir2/a.b"])
            roll = r.random()
            if roll < .15:
                git(c, "update-index", "--force-remove", path, env=env)
                continue
            if roll < .25:
                mode, sha = "160000", "%040x" % r.getrandbits(160)
            else:
                data = r.choice([b"", b"\0", b"\n", r.randbytes(r.randrange(2000)), b"line\n" * r.randrange(3000),
                                 # Similar to one another, so git stores them as deltas
                                 *[b"".join(b"%d\n" % (i if i != changed else -n) for i in range(1500))
                                   for changed, n in [(r.randrange(1500), r.randrange(99))] * 3]])
                sha = out(c, "hash-object", "-w", "--stdin", stdin=data)
                mode = r.choice(["100644", "100644", "100755", "120000"])
                if mode == "120000" and not data.strip(b"\0\n"):
                    mode = "100644"
            git(c, "update-index", "--add", "--replace", "--cacheinfo", f"{mode},{sha},{path}", env=env)
        tree = out(c, "write-tree", env=env)
        args = [a for p in parents for a in ("-p", out(c, "rev-parse", p))]
        return out(c, "commit-tree", tree, *args, stdin=b"commit %d\n" % self.n, env=env)

    def local(self, c):
        r, branch = self.r, self.rev(c)
        op = r.choice(["commit"] * 6 + ["merge", "branch", "branch", "rewind", "tag", "tag", "atag", "atag",
                                         "delete", "notes", "adopt", "adopt", "oddref", "gc"])
        if branch is None:
            op = r.choice(["commit", "adopt"])
        self.log.append(f"{os.path.basename(c)}: {op}")
        # D/F conflicts between local refs are git's to refuse, hence check=False
        if op == "commit":
            to = branch if branch and r.random() < .8 else "refs/heads/" + r.choice(self.BRANCHES)
            has = git(c, "rev-parse", "-q", "--verify", to, check=False).returncode == 0
            git(c, "update-ref", to, self.commit(c, [to] if has and r.random() < .95 else None), check=False)
        elif op == "merge":
            others = {out(c, "rev-parse", self.rev(c, r.choice(["heads", "remotes"])) or branch) for _ in range(r.choice([1, 1, 2]))}
            git(c, "update-ref", branch, self.commit(c, [branch, *sorted(others - {out(c, "rev-parse", branch)})]))
        elif op == "branch":
            git(c, "update-ref", "refs/heads/" + r.choice(self.BRANCHES), out(c, "rev-parse", branch), check=False)
        elif op == "rewind":
            p = git(c, "rev-parse", "-q", "--verify", branch + "~1", check=False)
            if p.returncode == 0:
                git(c, "update-ref", branch, p.stdout.decode().strip())
        elif op == "tag":
            git(c, "tag", "-f", r.choice(self.TAGS), branch, check=False)
        elif op == "atag":
            target = r.choice([branch, branch + "^{tree}", self.rev(c, "tags") or branch])
            git(c, "tag", "-f", "-a", "-m", f"t{self.n}", r.choice(self.TAGS), target, check=False)
        elif op == "delete":
            git(c, "update-ref", "-d", self.rev(c, r.choice(["heads", "tags"])) or branch)
        elif op == "notes":
            git(c, "notes", "add", "-f", "-m", f"n{self.n}", branch)
        elif op == "oddref":
            git(c, "update-ref", "refs/odd/" + r.choice("ab"), out(c, "rev-parse", r.choice([branch, branch + "^{tree}"])))
        elif op == "adopt":
            other = self.rev(c, "remotes/sql")
            if other:
                git(c, "update-ref", other.replace("refs/remotes/sql", "refs/heads"), out(c, "rev-parse", other), check=False)
        elif op == "gc":
            git(c, "pack-refs", "--all"); git(c, "repack", "-q", "-a", "-d", "-k")

    @staticmethod
    def clash(a, b):
        return a.startswith(b + "/") or b.startswith(a + "/")

    def push(self, c):
        r, args = self.r, []
        roll = r.random()
        for flag, odds in (("--force", .15), ("--atomic", .15), ("--dry-run", .08)):
            if r.random() < odds:
                args.append(flag)
        # Together with --force, git doesn't tell a helper that a delete was forced, so it stays refused
        lease = "--force" not in args and r.random() < .12
        specs = []
        if roll < .08:
            # --mirror would include the tracking refs, which the first push changes
            args.append("--prune"); specs = ["+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"]
        elif roll < .16:
            args.append("--all")
        elif roll < .24:
            args.append("--tags")
        else:
            for _ in range(r.choice([1, 1, 2, 3])):
                src = self.rev(c, r.choice(["heads", "heads", "heads", "tags", "notes", "odd"]))
                plus = "+" if r.random() < .1 else ""
                kind = r.random()
                if kind < .15:
                    names = [l.split("\t")[1] for l in refs(self.bare, c)]
                    if names:
                        specs.append(":" + r.choice(names))
                elif src and kind < .8:
                    specs.append(f"{plus}{src}:{src}")
                elif src and src.startswith("refs/heads/"):
                    src = r.choice([src, src + "~1", out(c, "rev-parse", src)])
                    if git(c, "rev-parse", "-q", "--verify", src, check=False).returncode == 0:
                        specs.append(f"{plus}{src}:refs/heads/{r.choice(self.BRANCHES)}")
            # Which of topic and topic/a wins, if one push adds both, depends on git's version
            by_name = {}
            for s in specs:
                name = s.split(":", 1)[1]
                if s[0] == ":" or not any(by_name[n][0] != ":" and self.clash(name, n) for n in by_name):
                    by_name[name] = s
            specs = list(by_name.values())
            if not specs:
                return
        if git(c, "for-each-ref", "--count=1").stdout == b"":
            return
        # Two cases where git refuses more, or less, than it has to:
        # it won't replace topic/a with topic in one atomic push, and a dry run skips that check
        old = [l.split("\t")[1] for l in refs(self.bare, c)]
        new = [s.split(":", 1)[1] for s in specs]
        clash = "--prune" in args or "--all" in args or "--tags" in args or any(
            self.clash(x, y) for x in new for y in old + new)
        if clash:
            args = [a for a in args if a not in ("--atomic", "--dry-run")]
        results = []
        for name, url in (("sql", self.sql), ("bare", self.bare)):
            a = args + ([f"--force-with-lease"] if lease else [])
            p = git(c, "push", "--porcelain", *a, name, *specs, check=False)
            err = p.stderr.decode(errors="replace")
            status = {}
            for line in p.stdout.decode(errors="replace").splitlines():
                f = line.split("\t")
                if len(f) == 3:
                    status[f[1].rsplit(":", 1)[1]] = f[0].strip() or "ok"
            if "panic" in err or "died of signal" in err or "error: " in err and "/src/" in err:
                raise Mismatch(f"helper crashed: {err[-600:]}")
            results.append((p.returncode != 0, status, p.stdout.decode(errors="replace") + err))
        a, b = results
        self.log.append(f"{os.path.basename(c)}: push {' '.join(args + ['--force-with-lease'] * lease + specs)} -> {b[1]}")
        if not a[1] and not b[1] and "No refs in common" in b[2]:
            return  # Nothing matched; git words this differently for helpers
        if a[0] != b[0] or a[1] != b[1]:
            raise Mismatch(f"push outcome differs\nsqlite: {a[2]}\nbare: {b[2]}")
        x, y = refs(self.sql, c), refs(self.bare, c)
        if x != y:
            raise Mismatch(f"refs differ\nsqlite: {x}\nbare: {y}\n{a[2]}")

    def fetch(self, c):
        self.log.append(f"{os.path.basename(c)}: fetch")
        for name in ("sql", "bare"):
            git(c, "fetch", "-q", "--prune", name)
        x, y = (out(c, "for-each-ref", f"--format=%(objectname) %(refname:lstrip=3)", f"refs/remotes/{n}") for n in ("sql", "bare"))
        if x != y:
            raise Mismatch(f"fetched refs differ\nsqlite: {x}\nbare: {y}")

    def run(self, steps):
        pushes = 0
        for _ in range(steps):
            c, roll = self.r.choice(self.clones), self.r.random()
            if roll < .5:
                self.local(c)
            elif roll < .88:
                self.push(c); pushes += 1
            else:
                self.fetch(c)
        verify(self.dir, self.sql, self.bare)
        for c in self.clones:
            p = git(c, "fsck", "--connectivity-only", check=False)
            # Git has the empty tree built in, but fsck still misses it
            missing = [l for l in p.stdout.decode().splitlines() if l.startswith(("missing", "broken")) and "4b825dc" not in l]
            if missing:
                raise Mismatch(f"{c} is incomplete: {missing}")
        return pushes


def race(seed, dir, workers=4, rounds=5):
    """Every push that git calls a success must still be in the branch at the end"""
    sql = f"sqlite://{dir}/race.db"
    git(dir, "init", "-q", "base"); git(f"{dir}/base", "commit", "-q", "--allow-empty", "-m", "base")
    git(f"{dir}/base", "push", "-q", sql, "main")

    def work(i):
        r, c, landed = random.Random(seed * 100 + i), f"{dir}/w{i}", []
        git(dir, "clone", "-q", "-b", "main", f"{dir}/base", c)
        for n in range(rounds):
            tree = out(c, "rev-parse", "HEAD^{tree}")
            head = out(c, "commit-tree", tree, "-p", "HEAD", "-m", f"{i} {n}")
            git(c, "update-ref", "refs/heads/main", head)
            time.sleep(r.random() * .01)
            p = git(c, "push", "--porcelain", sql, "main", f"main:refs/heads/own{i}", check=False)
            if any(l.split("\t")[0] in " *" and l.split("\t")[1].endswith(":refs/heads/main")
                   for l in p.stdout.decode().splitlines() if l.count("\t") == 2):
                landed.append(head)
            elif b"(fetch first)" not in p.stdout and b"(non-fast-forward)" not in p.stdout:
                raise Mismatch(f"push failed for another reason: {p.stdout.decode()}{p.stderr.decode()[-600:]}")
            git(c, "fetch", "-q", sql, "+main:refs/remotes/o/main")
            git(c, "update-ref", "refs/heads/main", "refs/remotes/o/main")
        return landed

    with concurrent.futures.ThreadPoolExecutor(workers) as pool:
        done = list(pool.map(work, range(workers)))
    git(dir, "clone", "-q", "--mirror", sql, "final")
    git(f"{dir}/final", "fsck", "--full")
    history = set(out(f"{dir}/final", "rev-list", "main").split())
    lost = [h for landed in done for h in landed if h not in history]
    if lost:
        raise Mismatch(f"{len(lost)} accepted pushes are missing from main")
    return sum(len(landed) for landed in done)


def one(job):
    seed, steps = job
    base = "/dev/shm" if os.path.isdir("/dev/shm") else None
    with tempfile.TemporaryDirectory(prefix="grs-fuzz-", dir=base) as dir:
        fuzz = None
        try:
            if seed % 10 == 9:
                return seed, None, 0, race(seed, dir)
            fuzz = Differential(seed, dir)
            return seed, None, fuzz.run(steps), 0
        except (Mismatch, subprocess.TimeoutExpired) as e:
            log = "\n".join(fuzz.log[-15:]) if fuzz else "race"
            return seed, f"{e}\n--- last steps\n{log}", 0, 0


def main():
    p = argparse.ArgumentParser()
    p.add_argument("binary"); p.add_argument("--seconds", type=float, default=50)
    p.add_argument("--seed", type=int); p.add_argument("--start", type=int, default=random.randrange(10**8) * 10)
    p.add_argument("--jobs", type=int, default=os.cpu_count()); p.add_argument("--steps", type=int, default=40)
    p.add_argument("--keep-going", action="store_true")
    a = p.parse_args()
    ENV["PATH"] = os.path.dirname(os.path.abspath(a.binary)) + ":" + ENV["PATH"]
    with tempfile.NamedTemporaryFile("w", prefix="grs-fuzz-config-") as f:
        f.write(CONFIG); f.flush()
        ENV["GIT_CONFIG_GLOBAL"] = f.name
        failures = run(a)
    sys.exit(bool(failures))


def run(a):
    if a.seed is not None:
        _, error, _, _ = one((a.seed, a.steps))
        print(error or "ok")
        return error

    runs = pushes = landed = failures = 0
    deadline = time.time() + a.seconds
    seeds = iter(range(a.start, a.start + 10**7))
    # Threads are enough, since the work happens in git
    with concurrent.futures.ThreadPoolExecutor(a.jobs) as pool:
        todo = {pool.submit(one, (next(seeds), a.steps)) for _ in range(a.jobs)}
        while todo:
            done, todo = concurrent.futures.wait(todo, return_when=concurrent.futures.FIRST_COMPLETED)
            for f in done:
                seed, error, n, l = f.result()
                runs += 1; pushes += n; landed += l
                if error:
                    failures += 1
                    print(f"✗ replay with --seed {seed} --steps {a.steps}\n{error}\n", flush=True)
                if time.time() < deadline and (a.keep_going or not failures):
                    todo.add(pool.submit(one, (next(seeds), a.steps)))
    print(f"{runs} runs, {pushes} pushes compared with git, {landed} racing pushes landed, {failures} failures (started at {a.start})")
    return failures


main()
