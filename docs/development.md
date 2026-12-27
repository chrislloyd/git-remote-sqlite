# Development

### Prerequisites

* [Zig](https://ziglang.org) 0.14.0
* [SQLite](https://www.sqlite.org) >= 3.35.0
* [libgit2](https://libgit2.org) >= 1.2.0
* [zlib](https://zlib.net)

## Building

1. Clone the repository:

   ```bash
   git clone https://github.com/chrislloyd/git-remote-sqlite.git
   cd git-remote-sqlite
   ```

2. Build the binary using Zig:

   ```bash
   zig build
   ```

3. Copy the binary to your path:

   ```bash
   sudo cp zig-out/bin/git-remote-sqlite /usr/local/bin/
   ```

4. The installation is complete. The binary functions as both a standalone command and as a Git remote helper.

## Testing

```shell
zig build test # all
zig build test:unit
zig build test:integration # e2e.sh and safety.sh
```

Compare speed with a bare git repository, on any repositories you like. `--growth` checks that small pushes and fetches don't slow down as history grows, and `--before` compares with an earlier `--json`:

```shell
zig build -Doptimize=ReleaseSafe
python3 src/bench.py zig-out/bin/git-remote-sqlite --repo . --growth --json after.json
```

Fuzz random git operations against a bare git repository (needs Python 3):

```shell
python3 src/fuzz.py zig-out/bin/git-remote-sqlite --seconds 50
```

A failure prints the seed that replays it. Any difference from git is a bug here unless `fuzz.py` says why it's expected.
