# stk - Stacked Pull Requests

A CLI tool for managing stacked pull requests on GitHub. Each commit in your local branch becomes a separate PR, with proper dependency chains.

## Before You Start

If you're looking for a stacked PR tool, you should probably use **[spr](https://ejoffe.github.io/spr/)**. It's a well-designed, battle-tested tool with excellent tradeoffs and active maintenance.

stk exists because I wanted something I could fully control and customize for my specific workflows. If you have similar needs, feel free to use or fork this project. Otherwise, spr is the better choice for most users.

## Why Stacked PRs?

Instead of one large PR, stacked PRs let you:
- Break features into reviewable chunks
- Get early feedback on foundational changes
- Merge incrementally as reviews complete
- Keep each PR focused and easy to review

## Installation

```bash
# Clone and add to PATH
git clone https://github.com/mbriggs/stk.git
export PATH="$PATH:/path/to/stk/bin"
```

**Requirements:**
- Ruby 3.0+
- Git 2.30+ (for atomic push support)
- GitHub account with repo access
- GitHub token with `repo` scope (auto-detected from `gh` CLI if installed)

## Quick Start

```bash
# 1. Configure your username (optional if using gh CLI or git config)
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

### `stk help`

Show help message with available commands and options.

```bash
stk help      # Show help
stk --help    # Same as above
stk -h        # Same as above
```

### `stk version`

Show installed version.

```bash
stk version   # Shows: stk 0.1.0
stk --version # Same as above
stk -v        # Same as above
```

### `stk update` (alias: `up`)

Push commits and create/update PRs for your stack.

```bash
stk update           # Create/update PRs
stk update --dry-run # Show what would happen
stk update --force   # Auto-close orphaned PRs without prompting
```

**Notes:**
- Uncommitted changes are automatically stashed and restored after update
- **Orphaned PRs:** When commits are removed or renamed, their old PRs become "orphaned". By default, stk prompts to close them; use `--force` to auto-close.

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

  checks:    ✓ passing  ✗ failing  ○ pending  - no checks
  approved:  ✓ approved  ○ pending/none
  mergeable: ✓ ready  ! conflicts  ⊘ blocked  ○ checking
  stack:     ✓ PRs below ready  ○ blocked by PR below
```

### `stk merge <pr-number>`

Merge a PR from your stack. PRs must be merged bottom-up (oldest first).

```bash
stk merge 123        # Merge PR #123
stk merge 123 --wait # Wait for merge bot (if using merge_action: comment)
```

**Merge will be blocked if:**
- CI checks are failing
- PR has merge conflicts
- A PR below in the stack is still open
- GitHub reports the PR is not mergeable

**Warning only (allows merge):** PR not yet approved

### `stk rename <old> <new>` (alias: `mv`)

Rename a branch in your stack. Creates a new PR and closes the old one.

```bash
stk rename old-name new-name
```

## Configuration

### User Config (`~/.stkrc`)

```yaml
username: your-github-username  # Auto-detected from gh CLI or git config
github_token: ghp_xxxx          # Optional if using gh CLI
```

**Auto-detection:** Username is detected from `gh api user` → gh config file → git config → config file.

### Repo Config (`.stk.yml`)

```yaml
target_branch: main          # Base branch for PRs (auto-detected from remote HEAD)
remote: origin               # Git remote (default: origin)
merge_method: rebase         # rebase, squash, or merge
merge_action: api            # api (direct merge) or comment (post merge command)
merge_comment: /merge        # Comment to post when merge_action: comment
```

**Auto-detection:** Repository is parsed from git remote URL. Target branch is detected from remote HEAD, falling back to `main` or `master`.

### GitHub Token

Token is loaded from (in order):
1. `GITHUB_TOKEN` environment variable
2. `GH_TOKEN` environment variable
3. `gh auth token` (works with keyring, file, or any gh auth backend)
4. `~/.config/gh/hosts.yml` (fallback for older gh versions)
5. `github_token` in `~/.stkrc`

Token needs `repo` scope for private repositories.

### Debug Logging

Enable debug output to see git commands and API calls:

```bash
STK_DEBUG=1 stk update --dry-run
```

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
- Empty or all-special-character titles generate random names like `untitled-a1b2c3d4`

**Note:** Full branch names (including username/target) cannot exceed 200 characters.

## PR Descriptions

Each PR's description automatically includes a "Stack" section showing all PRs in the stack with links. The current PR is marked with an arrow (⬅). A warning reminds reviewers not to merge manually via GitHub UI.

## Workflow

1. **Create commits** - Each commit = one PR
2. **Run `stk update`** - Creates/updates all PRs with proper base branches
3. **Get reviews** - PRs show dependency chain in description
4. **Merge bottom-up** - Use `stk merge` starting from the oldest PR
5. **Rebase and repeat** - After merging, rebase local branch and run `stk update` to update remaining PRs

## Troubleshooting

### "Could not detect username"
Username is auto-detected from `gh` CLI or git config. Either:
- Run `gh auth login` to set up the GitHub CLI
- Set `username: your-name` in `~/.stkrc`

### "Could not detect GitHub token"
Token is loaded from environment variables or `gh` CLI. Either:
- Run `gh auth login` (recommended)
- Set `GITHUB_TOKEN` environment variable
- Add `github_token: ghp_xxx` to `~/.stkrc`

### "Branch name collision"
Two commits generated the same branch name (e.g., "Add tests" and "Add Tests" both become `add-tests`). Rename one of the commits to have a unique title.

### "Branch name too long"
The full branch name (`username/target/slug`) exceeds 200 characters. Use a shorter commit title, or configure a shorter username/target branch.

### Stash pop failed
If stk can't restore your stashed changes after an update, you'll see instructions to manually run `git stash pop`. Your changes are safe in the stash.

### PR won't merge
Check `stk status` for the blocking reason:
- `✗` in checks = CI failing
- `!` in mergeable = merge conflicts, rebase needed
- `○` in stack = PR below must be merged first

## License

MIT
