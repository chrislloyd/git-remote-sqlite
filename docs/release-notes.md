The version before this could lose work. If you use it, update.

**Fixed**
- Pushes no longer overwrite someone else's commits, or drop history, tags or merged branches
- Submodules, empty files, annotated tags and unusual objects come back as they went in
- `--force-with-lease`, `--atomic` and `--dry-run` do what they say
- If two people push at once, the second waits its turn

**Better**
- The download only needs git. There are versions for Mac and Linux, on Intel and ARM
- Pushes and fetches only handle what's new, so they stay quick as history grows
- Databases are about a tenth of the size
- Clones check out the right default branch

**Moving a database from 0.0.1**

This version refuses databases made by 0.0.1, and leaves them as they are. To move one, clone it with 0.0.1 using `git clone --mirror`, then use this version to `git push --mirror` that clone to a new database.
