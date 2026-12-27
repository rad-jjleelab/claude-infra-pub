# Git Standards

On-demand reference for `~/.claude/CLAUDE.md` § Git Conventions.

---

## Commit Messages

```
<type>: Short imperative summary (<= 72 chars)

- What changed and why (not how — the diff shows how)
- Reference issue or PR if applicable
- Note breaking changes explicitly

Co-Authored-By: Claude <noreply@anthropic.com>
```

Types: `feat`, `fix`, `refactor`, `test`, `docs`, `chore`, `perf`, `style`

## Branch Strategy

- `main` / `master` — stable, always passing tests
- Feature branches: `feat/<short-description>`
- Bug fix branches: `fix/<short-description>`
- Never commit directly to `main`/`master` for non-trivial changes

## Remotes

Every project has up to two remotes:

| Remote | Target | Purpose |
|---|---|---|
| `origin` | GitHub (`git@github.com:jjleewustledu/...`) | Backup, collaboration, canonical history |
| `hpc` | `<user>@<chpc login alias>:<bare-repo>.git` | Deploy to cluster via `hpc/push.sh` |

`git push origin` and `git push hpc` are independent operations. The HPC
integration test workflow uses `hpc` only; it never pushes to `origin` as a
side effect.

## Semantic Versioning

`MAJOR.MINOR.PATCH` per semver.org:
- **MAJOR:** breaking API change
- **MINOR:** backward-compatible new feature
- **PATCH:** backward-compatible bug fix

Version must be consistent across `__init__.py`, `pyproject.toml`, and
`CHANGELOG.md`. Use `bump2version` to update all three atomically.
