#!/usr/bin/env python3
"""Measure git-remote-sqlite against plain git.

    bench.py <binary> [--repo PATH ...] [--growth] [--json OUT] [--before OLD.json]

Runs the everyday operations against a database and a bare git repository, and
reports the median time of several runs. It also counts the objects the helper
reads, writes and looks up, which is the same on every machine.

--growth does a one-commit push and fetch on made-up histories of 100, 1,000
and 10,000 commits. Those counts should stay flat.
"""
import argparse, json, os, statistics, subprocess, tempfile, time

ENV = {
    **{k: v for k, v in os.environ.items() if not k.startswith("GIT_")},
    "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull, "LC_ALL": "C.UTF-8",
    "GIT_AUTHOR_NAME": "b", "GIT_AUTHOR_EMAIL": "b@example.com",
    "GIT_COMMITTER_NAME": "b", "GIT_COMMITTER_EMAIL": "b@example.com",
    # Cleanup in the background would blur the times
    "GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": "gc.auto", "GIT_CONFIG_VALUE_0": "0",
    "GIT_CONFIG_KEY_1": "maintenance.auto", "GIT_CONFIG_VALUE_1": "false",
}
OPERATIONS = ["first push", "clone", "push one commit", "fetch one commit", "fetch nothing new"]


def git(cwd, *args, env=ENV, stdin=None):
    return subprocess.run(["git", *args], cwd=cwd, env=env, input=stdin, check=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE).stdout.decode(errors="replace").strip()


class Side:
    """One remote, and what each operation on it cost"""

    def __init__(self, dir, url):
        self.dir, self.url, self.times, self.objects = dir, url, {}, {}

    def measure(self, operation, cwd, *args):
        path = f"{self.dir}/stats"
        if os.path.exists(path):
            os.remove(path)
        start = time.perf_counter()
        git(cwd, *args, env={**ENV, "GIT_REMOTE_SQLITE_STATS": path})
        self.times.setdefault(operation, []).append(time.perf_counter() - start)
        if os.path.exists(path):
            with open(path) as f:
                lines = [json.loads(l) for l in f]
            self.objects[operation] = {k: sum(l[k] for l in lines) for k in lines[0]}


def edit(repo, branch, n):
    """Commit a change to one file that's already there"""
    path = [p for p in git(repo, "ls-tree", "-r", "--name-only", branch).splitlines() if not p.startswith('"')][-1]
    env = {**ENV, "GIT_INDEX_FILE": f"{repo}/bench-index"}
    blob = git(repo, "hash-object", "-w", "--stdin", stdin=b"edit %d\n" % n)
    git(repo, "read-tree", branch, env=env)
    git(repo, "update-index", "--cacheinfo", f"100644,{blob},{path}", env=env)
    commit = git(repo, "commit-tree", git(repo, "write-tree", env=env), "-p", branch, "-m", f"edit {n}")
    git(repo, "update-ref", branch, commit)


def bench(source, heavy, light):
    with tempfile.TemporaryDirectory(prefix="grs-bench-") as dir:
        repo = f"{dir}/repo.git"
        git(dir, "clone", "-q", "--bare", f"file://{os.path.abspath(source)}", repo)
        branch = git(repo, "symbolic-ref", "HEAD")
        sides = {"sqlite": Side(dir, None), "git": Side(dir, None)}
        for run in range(heavy):
            for name, side in sides.items():
                target = f"{dir}/{name}-{run}"
                if name == "git":
                    git(dir, "init", "-q", "--bare", target)
                side.url = ("sqlite://" if name == "sqlite" else "file://") + target
                side.measure("first push", repo, "push", "-q", side.url, branch)
                side.measure("clone", dir, "clone", "-q", "--mirror", side.url, f"{target}-clone")
        size = {name: sum(os.path.getsize(os.path.join(d, f)) for d, _, fs in os.walk(f"{dir}/{name}-0") for f in fs)
                or os.path.getsize(f"{dir}/{name}-0") for name in sides}
        for n in range(light):
            edit(repo, branch, n)
            for name, side in sides.items():
                clone = f"{dir}/{name}-{heavy - 1}-clone"
                side.measure("push one commit", repo, "push", "-q", side.url, branch)
                side.measure("fetch one commit", clone, "fetch", "-q")
                side.measure("fetch nothing new", clone, "fetch", "-q")
        return {
            "commits": int(git(repo, "rev-list", "--count", branch)),
            "bytes": size,
            "seconds": {n: {o: statistics.median(t) for o, t in s.times.items()} for n, s in sides.items()},
            "objects": sides["sqlite"].objects,
        }


def made_up(dir, commits):
    """A linear history over 200 files, one changed per commit"""
    path, stream = f"{dir}/made-up-{commits}", [b"feature done\n"]
    for i in range(commits):
        data = b"%d\n" % i * 20
        files = range(200) if i == 0 else [i % 200]
        stream.append(b"commit refs/heads/main\ncommitter b <b@example.com> %d +0000\ndata 1\nx\n" % (1700000000 + i))
        stream += [b"M 100644 inline d%d/f%d\ndata %d\n%s\n" % (f % 14, f, len(data), data) for f in files]
    git(dir, "init", "-q", "--bare", "-b", "main", path)
    git(path, "fast-import", "--quiet", stdin=b"".join(stream) + b"done\n")
    return path


def touched(o):
    return f"{sum(o.values()):,}" if o else "0"


def report(name, r, before):
    old = before.get(name)
    print(f"\n{name}: {r['commits']:,} commits, {r['bytes']['sqlite'] / 1e6:.1f} MB, git {r['bytes']['git'] / 1e6:.1f} MB"
          + (f", was {old['bytes']['sqlite'] / 1e6:.1f} MB" if old else ""))
    print(f"  {'':18}{'before':>9}" * bool(old) + f"  {'':18}" * (not old) + f"{'sqlite':>9}{'git':>9}{'objects':>12}" + f"{'before':>12}" * bool(old))
    for o in OPERATIONS:
        s = r["seconds"]
        print(f"  {o:18}" + (f"{old['seconds']['sqlite'][o]:8.2f}s" if old else "") + f"{s['sqlite'][o]:8.2f}s{s['git'][o]:8.2f}s"
              f"{touched(r['objects'].get(o)):>12}" + (f"{touched(old['objects'].get(o)):>12}" if old else ""))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("binary"); p.add_argument("--repo", action="append", default=[])
    p.add_argument("--growth", action="store_true"); p.add_argument("--json"); p.add_argument("--before")
    p.add_argument("--heavy", type=int, default=3, help="runs of first push and clone")
    p.add_argument("--light", type=int, default=5, help="runs of everything else")
    a = p.parse_args()
    ENV["PATH"] = os.path.dirname(os.path.abspath(a.binary)) + ":" + ENV["PATH"]
    before = {}
    if a.before:
        with open(a.before) as f:
            before = json.load(f)
    results = {}
    with tempfile.TemporaryDirectory(prefix="grs-bench-") as dir:
        sources = [(os.path.basename(os.path.abspath(r)), r, a.heavy) for r in a.repo]
        if a.growth:
            sources += [(f"made-up {n}", made_up(dir, n), 1) for n in (100, 1000, 10000)]
        for name, source, heavy in sources:
            results[name] = bench(source, heavy, a.light)
            report(name, results[name], before)
    if a.json:
        with open(a.json, "w") as f:
            json.dump(results, f, indent=1)


main()
