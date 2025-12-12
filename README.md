# stk - Stacked Pull Requests

A CLI tool for managing stacked pull requests on GitHub. Each commit in your local branch becomes a separate PR, with proper dependency chains.

## Why Stacked PRs?

Instead of one large PR with many changes, stacked PRs let you:
- Break large features into reviewable chunks
- Get early feedback on foundational changes
- Merge incrementally as reviews complete
- Keep each PR focused and easy to review

## Installation

```bash
# Clone and add to PATH
git clone https://github.com/mbriggs/stk.git
export PATH="$PATH:/path/to/stk/bin"
```

Requires Ruby 3.0+.

## Quick Start

```bash
# 1. Configure your username
echo "username: your-github-username" >> ~/.stkrc

# 2. Create commits on a local branch
git checkout -b my-feature
# ... make changes ...
git commit -m "Add user model"
git commit -m "Add user controller"
git commit -m "Add user views"

# 3. Push stack and create PRs
stk update

# 4. Check status
stk status

# 5. Merge bottom PR when approved
stk merge 123
```

## Commands

### `stk update` (alias: `up`)

Push commits and create/update PRs for your stack.

```bash
stk update           # Create/update PRs
stk update --dry-run # Show what would happen
stk update --force   # Auto-close orphaned PRs
```

Each commit becomes a PR. Branch names are derived from commit titles:
```
commit: "Add user authentication"
branch: mbriggs/main/add-user-authentication
```

### `stk status` (alias: `st`)

Show the current state of your stack with CI and review status.

```
Stack (3 commits):

[✓✓✓✓] #125: Add user views
     https://github.com/owner/repo/pull/125
[✓✓✓✓] #124: Add user controller
     https://github.com/owner/repo/pull/124
[✓○✓✓] #123: Add user model
     https://github.com/owner/repo/pull/123

Legend: [checks|approved|mergeable|stack]
```

### `stk merge <pr-number>`

Merge a PR from your stack. PRs must be merged bottom-up.

```bash
stk merge 123        # Merge PR #123
stk merge 123 --wait # Wait for merge bot (if using merge_action: comment)
```

### `stk rename <old> <new>`

Rename a branch in your stack. Creates a new PR and closes the old one.

```bash
stk rename old-name new-name
```

## Configuration

### User Config (`~/.stkrc`)

```yaml
username: your-github-username
github_token: ghp_xxxx  # Optional if using gh CLI
```

### Repo Config (`.stk.yml`)

```yaml
target_branch: main          # Base branch for PRs (auto-detected)
remote: origin               # Git remote (default: origin)
merge_method: rebase         # rebase, squash, or merge
merge_action: api            # api or comment
merge_comment: /merge        # Comment to post when merge_action: comment
```

### GitHub Token

Token is loaded from (in order):
1. `GITHUB_TOKEN` environment variable
2. `GH_TOKEN` environment variable
3. `~/.config/gh/hosts.yml` (gh CLI config)
4. `github_token` in `~/.stkrc`

Token needs `repo` scope for private repositories.

## WIP Commits

Commits starting with "WIP" (case-insensitive) are treated as work-in-progress:

```bash
git commit -m "WIP: experimenting with approach"
```

- `stk update` stops at the first WIP commit
- PRs are only created for commits before the WIP
- Remove the WIP prefix when ready to create a PR

## Branch Naming

Branches follow the pattern: `{username}/{target_branch}/{slug}`

Example: `mbriggs/main/add-user-authentication`

The slug is generated from the commit title:
- Converted to lowercase
- Non-alphanumeric characters removed
- Spaces become hyphens
- Limited to 50 characters

## Workflow

1. **Create commits** - Each commit = one PR
2. **Run `stk update`** - Creates/updates all PRs with proper base branches
3. **Get reviews** - PRs show dependency chain in description
4. **Merge bottom-up** - Use `stk merge` starting from the oldest PR
5. **Rebase and repeat** - After merging, rebase and update remaining PRs

## Requirements

- Ruby 3.0+
- Git
- GitHub repository

## License

MIT
