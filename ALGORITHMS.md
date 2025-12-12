# Algorithms and Key Logic

Core algorithms in stk, with code references for each.

## Commit Ordering

Commits are stored internally in **bottom-to-top order** (oldest first):

```
Internal order:     Display order:
[0] Add model       [2] Add views      ← top (most recent)
[1] Add controller  [1] Add controller
[2] Add views       [0] Add model      ← bottom (oldest)
```

This matches git log `--reverse` output and the natural PR dependency order (PR 0 is the base for PR 1).

**Location**: `stack.rb` - `get_local_commits_with_wip_info`

## Commit Hash Lifecycle

Commits accumulate fields as they flow through the system:

### Stage 1: From Git.log

Raw commit data from git:

```ruby
{
  sha: "abc123...",
  title: "Add user model",
  body: "Detailed description..."
}
```

### Stage 2: After get_local_commits_with_wip_info

Branch info added:

```ruby
{
  sha: "abc123...",
  title: "Add user model",
  body: "...",
  branch: "mbriggs/main/add-user-model",  # generated from slugified title
  index: 0                                  # position in stack (0 = bottom)
}
```

### Stage 3: During update (before PR creation)

Existing PR reference added (if any):

```ruby
{
  ...,
  existing_pr: { number: 123, ... }  # or nil if no PR exists
}
```

### Stage 4: During update (after PR creation)

PR now attached:

```ruby
{
  ...,
  pr: { number: 123, title: "...", head: "...", base: "..." }
}
```

### Stage 5: After status

PR status info added:

```ruby
{
  ...,
  pr: { ... },
  checks: :passing,      # :passing, :failing, :pending, :none
  approved: true,        # boolean
  mergeable: true        # true, :conflict, :blocked, false
}
```

### Field Reference

| Field | Type | Added By | Description |
|-------|------|----------|-------------|
| `sha` | String | Git.log | Full commit SHA |
| `title` | String | Git.log | Commit subject line |
| `body` | String | Git.log | Commit body (may be empty) |
| `branch` | String | get_local_commits_with_wip_info | Generated branch name |
| `index` | Integer | get_local_commits_with_wip_info | Position in stack (0 = bottom) |
| `existing_pr` | Hash/nil | update | PR if one exists before update |
| `pr` | Hash/nil | update, status | Associated PR |
| `checks` | Symbol | status | CI status |
| `approved` | Boolean | status | Has approving review |
| `mergeable` | Symbol/Boolean | status | Merge status |

## Branch Name Generation (Slugification)

Commit titles are converted to branch-safe slugs:

```ruby
def slugify(title)
  # Handle nil/empty - generate random name
  return "untitled-#{SecureRandom.hex(4)}" if title.nil? || title.strip.empty?

  title
    .unicode_normalize(:nfkd)           # Decompose unicode (é → e)
    .encode('ASCII', fallback: ->(_) { '' })  # Drop non-ASCII
    .downcase
    .gsub(/[^a-z0-9\s-]/, '')           # Remove special chars
    .gsub(/\s+/, '-')                   # Spaces → hyphens
    .gsub(/-+/, '-')                    # Collapse multiple hyphens
    .gsub(/^-|-$/, '')                  # Trim leading/trailing
    .slice(0, 50)                       # Limit length
    .then { |s| s.empty? ? "untitled-#{SecureRandom.hex(4)}" : s }
end
```

Full branch name: `{username}/{target_branch}/{slug}`

Example: `mbriggs/main/add-user-authentication`

**Edge cases:**
- Nil or whitespace-only titles → `untitled-a1b2c3d4` (random hex)
- All special characters removed → `untitled-a1b2c3d4`
- Full branch name > 200 chars → raises `ValidationError`

**Location**: `Stack#slugify` method in `stack.rb`

## WIP Detection

Commits starting with "WIP" (case-insensitive) stop processing:

```ruby
def wip_commit?(title)
  title.strip =~ /^wip(\s|:|$)/i
end
```

Matches: `WIP`, `WIP:`, `wip something`, `WIP: foo`
Does not match: `Wipe`, `Wippy`, `NewWIP`

When a WIP commit is found:
1. All commits before it are processed normally
2. The WIP commit and everything after it are ignored
3. User sees a message about the WIP stoppage

**Location**: `Stack#wip_commit?` method in `stack.rb`

## Stack Reordering Detection

Detects when commits have been reordered (e.g., via `git rebase -i`):

```ruby
def commits_reordered?(local_commits, pr_by_branch)
  existing_prs = local_commits
    .map { |c| pr_by_branch[c[:branch]] }
    .compact

  return false if existing_prs.size < 2

  expected_base = target_branch
  existing_prs.each do |pr|
    return true if pr[:base] != expected_base
    expected_base = pr[:head]  # Next PR should be based on this one
  end

  false
end
```

If reordered, all PRs are first flattened to target_branch, then re-chained in the new order. This avoids GitHub API conflicts when changing base branches in a cycle.

**Location**: `Stack#commits_reordered?` method in `stack.rb`

## PR Base Chain Management

PRs form a chain where each PR's base is the previous PR's head:

```
target_branch (main)
    ↑
PR #1 (add-model)        base: main
    ↑
PR #2 (add-controller)   base: add-model
    ↑
PR #3 (add-views)        base: add-controller
```

During update:
1. Push all branches atomically with `--force` (rebased commits)
2. If reordered: flatten all PRs to target_branch first
3. Create/update PRs in order, setting each base to previous branch
4. Track all changes in `RollbackState` for atomic recovery on failure

**Location**: `Stack#update` method in `stack.rb`

## Orphan PR Detection

Orphaned PRs are those that no longer have a corresponding local commit:

```ruby
local_branches = local_commits.map { |c| c[:branch] }
orphaned = our_prs.reject { |pr| local_branches.include?(pr[:head]) }
```

This happens when:
- A commit is removed (squashed, dropped)
- A commit title changes (new slug = new branch)
- Work is abandoned

Orphaned PRs can be closed automatically (`--force`) or prompted interactively via `Stk.handle_orphaned_prs`.

**Location**: `Stack#find_orphaned_prs` and `Stk.handle_orphaned_prs` in `stack.rb` / `stk.rb`

## Collision Detection

Prevents two commits from generating the same branch name:

```ruby
def check_collisions!(commits)
  branches = commits.map { |c| c[:branch] }
  return if branches.uniq.length == branches.length

  duplicates = branches.group_by(&:itself)
    .select { |_, v| v.size > 1 }
    .keys
  abort "Branch name collision: #{duplicates.join(', ')}"
end
```

This can happen with similar commit titles:
- "Add tests" and "Add Tests" both → `add-tests`

**Location**: `Stack#check_collisions!` method in `stack.rb`

## PR Status Aggregation

For each PR, status is determined from multiple sources:

### Check Status
```ruby
check_status = if check_runs.empty?
  :none
elsif check_runs.all? { |c| c['conclusion'] == 'success' }
  :passing
elsif check_runs.any? { |c| c['status'] == 'in_progress' || c['status'] == 'queued' }
  :pending
else
  :failing
end
```

### Approval Status
Only the most recent review per user counts:
```ruby
reviews_by_user = reviews.group_by { |r| r['user']['login'] }
latest_reviews = reviews_by_user.transform_values { |rs| rs.max_by { |r| r['submitted_at'] } }
approved = latest_reviews.values.any? { |r| r['state'] == 'APPROVED' }
```

### Mergeable Status
Maps GitHub's `mergeable_state` to our states:
- `clean`, `has_hooks`, `unstable` → `true`
- `dirty` → `:conflict`
- `blocked` → `:blocked`
- other → `false`

**Location**: `GitHubProvider#pr_status` method in `providers/github.rb`

## Stack Status Calculation

The "stack" column in status output shows if all PRs below are mergeable:

```ruby
stack_ok = if below_index < 0
  true  # Bottom of stack, no dependencies
else
  commits[0..below_index].all? { |c| c[:pr] && c[:mergeable] == true }
end
```

A PR can only be merged when:
1. Its own checks pass
2. It has approval (warning only, not blocking)
3. No merge conflicts
4. All PRs below it are mergeable

**Location**: `Stk.format_status_icon` in `stk.rb`

## Merge Order Enforcement

PRs must be merged bottom-to-top:

```ruby
(0...commit_index).each do |i|
  below_commit = local_commits[i]
  below_pr = pr_by_branch[below_commit[:branch]]
  if below_pr && below_pr[:state] == 'open'
    return { status: :blocked_by_pr, blocking_pr: below_pr, ... }
  end
end
```

This ensures the dependency chain is respected. You can't merge PR #3 until PRs #1 and #2 are merged.

**Location**: `Stack#merge` method in `stack.rb`

## PR Body Stack Formatting

PR descriptions include a "Stack" section showing all related PRs:

```ruby
def format_stack_markdown(current_commit, all_commits)
  lines = []
  all_commits.reverse.each do |commit|
    is_current = commit[:sha] == current_commit[:sha]
    suffix = is_current ? ' ⬅' : ''

    if commit[:pr]
      lines << "- [##{commit[:pr][:number]}](#{pr_url}) #{commit[:title]}#{suffix}"
    else
      lines << "- #{commit[:title]}#{suffix}"
    end
  end
  lines.join("\n")
end
```

Output:
```markdown
**Stack**:
- [#125](url) Add views
- [#124](url) Add controller ⬅
- [#123](url) Add model

⚠️ *Part of a stack created by stk. Do not merge manually using the UI.*
```

**Note:** Single-commit stacks don't get the stack section added.

**Location**: `Stack#format_body_with_stack` and `Stack#format_stack_markdown` methods in `stack.rb`

## Reference Updates on Rename

When a branch is renamed, other PRs in the stack may reference the old PR number in their body. These references are updated:

```ruby
def update_stack_references(our_prs, old_pr_number, new_pr_number, old_branch, new_branch)
  related_prs.each do |related_pr|
    new_body = body
      .gsub(/##{old_pr_number}(?!\d)/, "##{new_pr_number}")  # #123 but not #1234
      .gsub(old_branch, new_branch)

    if new_body != body
      update_pr(related_pr[:number], body: new_body)
    end
  end
end
```

The regex `(?!\d)` prevents replacing `#12` within `#123`.

**Location**: `Stack#update_stack_references` method in `stack.rb`

## Configuration Resolution

Config is loaded with precedence: defaults < user config < repo config

```ruby
config = DEFAULTS
  .merge(symbolize_keys(user_config))   # ~/.stkrc
  .merge(symbolize_keys(repo_config))   # .stk.yml
```

Auto-detection order for values:
- **Username**: `gh api user` → gh config file → git config user.name → error
- **Token**: GITHUB_TOKEN → GH_TOKEN → `gh auth token` → gh config file → ~/.stkrc → error
- **Target branch**: remote HEAD → main → master → error
- **Owner/repo**: parsed from git remote URL (SSH or HTTPS format)

**Location**: `Config#initialize` and `Config#detect_*` methods in `config.rb`

## Git Input Validation

All git inputs are validated to prevent command injection:

```ruby
VALID_REF_PATTERN = /\A[a-zA-Z0-9][a-zA-Z0-9._\/-]*\z/

def validate_ref!(value, name)
  return if value =~ VALID_REF_PATTERN &&
            !value.include?('..') &&
            !value.start_with?('-')
  raise Error, "Invalid #{name}: #{value.inspect}"
end
```

Allows: `main`, `feature/foo`, `v1.0.0`
Blocks: `; rm -rf`, `--version`, `foo..bar`

Additional validation for refspecs (`validate_refspec!`) handles:
- SHA validation (40-char hex)
- `refs/heads/` path traversal prevention
- Empty components (for delete operations like `:branch`)

**Location**: `Git.validate_ref!` and `Git.validate_refspec!` methods in `git.rb`

## Rollback on Update Failure

If any GitHub API call fails during update, partial changes are rolled back:

```ruby
class RollbackState
  attr_accessor :pushed_branches   # [branch, ...] - new branches to delete
  attr_accessor :created_prs       # [[number, branch], ...] - PRs to close
  attr_accessor :base_changes      # [[pr_number, old_base], ...] - bases to restore
end
```

Rollback executes in reverse order:
1. Restore original base refs for modified PRs
2. Close newly created PRs
3. Delete newly pushed branches

This ensures the stack returns to its pre-update state on any failure.

**Location**: `Stack::RollbackState` class and `Stack#perform_rollback` method in `stack.rb`
