# Database Schema

**git_objects**: Stores git objects (blobs, trees, commits, tags)

| Column | Type | Constraints | Description |
|--|--|--|--|
| `id` | INTEGER | PRIMARY KEY | What `base_id` refers to |
| `sha` | TEXT | NOT NULL, UNIQUE, CHECK(length(sha) = 40 AND sha GLOB '[0-9a-f]*') | Object SHA hash |
| `type` | TEXT | NOT NULL, CHECK(type = 'blob' OR type = 'tree' OR type = 'commit' OR type = 'tag') | Object type (blob, tree, commit, tag) |
| `size` | INTEGER | NOT NULL | Size of the object, in bytes |
| `base_id` | INTEGER | FOREIGN KEY REFERENCES git_objects(id) | If set, `data` is a delta to apply to this object |
| `data_size` | INTEGER | NOT NULL | Size of `data` before compression |
| `data` | BLOB | NOT NULL | Object or [delta](https://git-scm.com/docs/gitformat-pack#_deltified_representation), compressed with zlib |

An object is only here if everything it refers to is too, so a push can stop at objects that are already stored.

*Indexes:*
- `CREATE INDEX idx_git_objects_type ON git_objects(type, size);` - For efficient queries by object type, such as the largest files

**git_refs**: Stores git references

| Column | Type | Constraints | Description |
|--|--|--|--|
| `name` | TEXT | PRIMARY KEY, CHECK(name GLOB 'refs/*') | Reference name (e.g., 'refs/heads/main') |
| `sha` | TEXT | NOT NULL, FOREIGN KEY REFERENCES git_objects(sha) | Commit SHA the ref points to |
| `type` | TEXT | NOT NULL, CHECK(type IN ('branch', 'tag', 'remote')) | Reference type (branch, tag, remote) |

*Indexes:*
- `CREATE INDEX idx_git_refs_sha ON git_refs(sha);` - For finding all refs pointing to a specific commit

**git_symbolic_refs**: Stores symbolic references (like HEAD)

| Column | Type | Constraints | Description |
|--|--|--|--|
| `name` | TEXT | PRIMARY KEY | Symbolic reference name (e.g., 'HEAD') |
| `target` | TEXT | NOT NULL, FOREIGN KEY REFERENCES git_refs(name) | Target reference path |

`HEAD` is the default branch, which a clone checks out. A push sets it if it's missing or its branch is gone. To pick another:

```sql
UPDATE git_symbolic_refs SET target = 'refs/heads/main' WHERE name = 'HEAD';
```

**git_config**: Stores git configuration settings

| Column | Type | Constraints | Description |
|--|--|--|--|
| `key` | TEXT | PRIMARY KEY | Configuration key |
| `value` | TEXT | NOT NULL | Configuration value |
