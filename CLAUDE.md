# Claude Guide

Quick orientation for working on this codebase.

## What is this?

CLI tool for managing stacked PRs on GitHub. Each local commit becomes a separate PR with proper dependency chains.

## Documentation

- **README.md** - User-facing: installation, commands, configuration, workflow
- **ARCHITECTURE.md** - Code structure: layers, modules, data flow, design decisions
- **ALGORITHMS.md** - Key logic: ordering, slugification, WIP detection, merge rules, validation

## Key Files

| File | Purpose |
|------|---------|
| `lib/stk.rb` | Entry points, output formatting, stash handling, orphan prompting. Start here for understanding the public API. |
| `lib/stk/stack.rb` | Core logic. All the interesting algorithms live here. Inner classes: `ValidationError`, `UpdateRollbackError`, `RollbackState`. |
| `lib/stk/cli.rb` | Argument parsing. Thin layer, rarely needs changes. |
| `lib/stk/git.rb` | Git wrapper. Input validation (`VALID_REF_PATTERN`) happens here. |
| `lib/stk/log.rb` | Debug logging. Enable with `STK_DEBUG=1`. |
| `lib/stk/providers/github.rb` | GitHub API. Retries, error handling, response normalization. |
| `lib/stk/config.rb` | Config loading and auto-detection. |

## Architecture in One Sentence

CLI parses args → `Stk` module orchestrates and formats output → `Stack` does logic and returns data → `Git`/`GitHubProvider` handle external calls.

## Important Patterns

1. **Stack returns data, Stk prints** - All `puts` in `lib/stk.rb`, not in `stack.rb`
2. **Commits ordered bottom-to-top** - Index 0 is oldest (base of stack)
3. **All git inputs validated** - See `VALID_REF_PATTERN` in `git.rb`
4. **PRs normalized to hashes** - See `normalize_pr` in `github.rb`
5. **Rollback on failure** - `RollbackState` tracks changes, rolls back on API errors
6. **Stash on update** - Auto-stashes uncommitted changes, restores after
7. **Orphaned PR prompting** - Prompts via `$stdin` if TTY, auto-closes with `--force`
8. **Debug logging** - `STK_DEBUG=1` shows git commands and API calls
9. **Typed exceptions** - `Config::Error`, `Git::Error`, `GitHubProvider::APIError`, `Stack::ValidationError`, `Stack::UpdateRollbackError`

## Data Structures

**Commit hash** (accumulates fields as it flows through system):
```ruby
{
  sha: "abc123...",           # From Git.log
  title: "Add feature",       # From Git.log
  body: "Description...",     # From Git.log
  branch: "user/main/slug",   # Added by get_local_commits_with_wip_info
  index: 0,                   # Added by get_local_commits_with_wip_info (0 = bottom)
  existing_pr: { ... },       # Added by update (PR before update, or nil)
  pr: { ... },                # Added by update/status (current PR, or nil)
  checks: :passing,           # Added by status (:passing, :failing, :pending, :none)
  approved: true,             # Added by status
  mergeable: true             # Added by status (true, :conflict, :blocked, false)
}
```

**PR hash** (normalized from GitHub API):
```ruby
{
  number: 123,                # GitHub PR number (Integer)
  title: "PR title",
  body: "PR body",
  state: "open",              # "open" or "closed"
  head: "branch-name",        # Head branch
  base: "main",               # Base branch
  mergeable: true,            # Can merge (Boolean or nil)
  merged: false               # Already merged (Boolean)
}
```

## Common Tasks

**Adding a new command:**
1. Add to `CLI::COMMANDS` in `cli.rb`
2. Add case in `CLI#run`
3. Add method in `lib/stk.rb` (handles output)
4. Add method in `stack.rb` (returns data)
5. Add error handling: rescue `Config::Error`, `Git::Error`, `GitHubProvider::APIError`, `Stack::ValidationError`, `Stack::UpdateRollbackError` with `print_*_error` helpers

**Changing output format:**
Edit `lib/stk.rb` only. Stack methods return data hashes.

**Adding GitHub API calls:**
Add method to `GitHubProvider`. Use existing `get`/`post`/`patch` helpers.

**Changing branch naming:**
Edit `Stack#slugify` method in `stack.rb`.

## Gotchas

- **Commit ordering** - Index 0 is the *bottom* of the stack (oldest), not the top. Display is reversed via `commits.reverse`.
- **PR numbers vs indices** - `commit[:pr][:number]` is the GitHub PR number, `commit[:index]` is position in stack. Don't confuse them.
- **User interaction** - `handle_orphaned_prs` reads from `$stdin` when prompting. Only prompts if `$stdin.tty?` is true. Can't test without mocking.
- **Nil PRs** - A commit may not have a PR yet (`commit[:pr]` is nil). Always check before accessing PR fields.
- **Hash keys are symbols** - Config uses symbols (`:username`), GitHub responses are normalized to symbols (`:number`, `:title`).
- **Stash failures** - If `git stash pop` fails after update, user sees recovery instructions. Changes are safe in stash.
- **WIP stops processing** - First commit matching `/^wip(\s|:|$)/i` stops the stack. Commits after WIP are ignored.

## Don'ts

- **Don't add `puts`/`abort` to `stack.rb`** - All output goes in `lib/stk.rb`. Stack returns data or raises typed exceptions.
- **Don't use generic exceptions** - Use `Stack::ValidationError` for validation failures, `Stack::UpdateRollbackError` for update failures. Stk handles formatting.
- **Don't skip input validation** - Any string going to a git command must be validated. See `validate_ref!` in `git.rb`.
- **Don't assume PR fields exist** - Use `dig` or nil checks. GitHub responses can be inconsistent.
- **Don't use string keys for PR hashes** - Everything is normalized to symbols in `normalize_pr`.
- **Don't forget atomic pushes** - Multiple branches should push with `atomic: true` to avoid partial state.

## Verification

```bash
# Syntax check
ruby -c lib/stk.rb lib/stk/stack.rb lib/stk/cli.rb

# Verify files load
ruby -r ./lib/stk -e "puts 'ok'"

# Run tests
rake test

# Dry run (safe, no side effects)
stk update --dry-run

# Check status (read-only)
stk status

# Debug mode (shows git commands and API calls)
STK_DEBUG=1 stk update --dry-run
```

## Testing

Tests use minitest with two test doubles:

- **DiagnosticProvider** (`test/support/diagnostic_provider.rb`) - Mimics GitHubProvider, records calls, can simulate failures
- **DiagnosticGit** (`test/support/diagnostic_git.rb`) - Mimics Git module via stub block

**What's tested:**
- Pure functions: slugify, wip_commit?, commits_reordered?
- Stack orchestration: PR creation order, base updates, WIP handling, collision detection
- Rollback: PR closure, branch deletion on failure

**What's NOT tested (by design):**
- GitHubProvider HTTP calls (trust net/http)
- Git command execution (trust Open3)
- CLI argument parsing (trivial)
- User prompting via `$stdin` (requires TTY mock)
- Stash edge cases (requires real git repo)

**Adding tests:**
```ruby
def test_something
  DiagnosticGit.stub do |git|
    git.commits = [{ sha: 'abc', title: 'Test', body: '' }]

    result = make_stack.update

    assert @provider.called?(:create_pr)
  end
end
```
