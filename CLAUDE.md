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
| `lib/stk.rb` | Entry points, output formatting. Start here for understanding the public API. |
| `lib/stk/stack.rb` | Core logic. All the interesting algorithms live here. |
| `lib/stk/cli.rb` | Argument parsing. Thin layer, rarely needs changes. |
| `lib/stk/git.rb` | Git wrapper. Input validation happens here. |
| `lib/stk/providers/github.rb` | GitHub API. Retries, error handling, response normalization. |
| `lib/stk/config.rb` | Config loading and auto-detection. |

## Architecture in One Sentence

CLI parses args → `Stk` module orchestrates and formats output → `Stack` does logic and returns data → `Git`/`GitHubProvider` handle external calls.

## Important Patterns

1. **Stack returns data, Stk prints** - All `puts` in `lib/stk.rb`, not in `stack.rb`
2. **Commits ordered bottom-to-top** - Index 0 is oldest (base of stack)
3. **All git inputs validated** - Check `VALID_REF_PATTERN` in `git.rb`
4. **PRs normalized to hashes** - See `normalize_pr` in `github.rb`
5. **Rollback on failure** - Update tracks changes in `RollbackState`, rolls back on API errors
6. **Debug logging** - Set `STK_DEBUG=1` to see git commands and API calls
7. **Comprehensive error handling** - All Stk methods catch `Config::Error`, `Git::Error`, `GitHubProvider::APIError` with user-friendly formatting

## Common Tasks

**Adding a new command:**
1. Add to `CLI::COMMANDS` in `cli.rb`
2. Add case in `CLI#run`
3. Add method in `lib/stk.rb` (handles output)
4. Add method in `stack.rb` (returns data)
5. Add error handling: rescue `Config::Error`, `Git::Error`, `GitHubProvider::APIError` with `print_*_error` helpers

**Changing output format:**
Edit `lib/stk.rb` only. Stack methods return data hashes.

**Adding GitHub API calls:**
Add method to `GitHubProvider`. Use existing `get`/`post`/`patch` helpers.

**Changing branch naming:**
Edit `slugify` in `stack.rb:494-508`.

## Gotchas

- **Commit ordering** - Index 0 is the *bottom* of the stack (oldest), not the top. Display is reversed.
- **PR numbers vs indices** - `commit[:pr][:number]` is the GitHub PR number, `commit[:index]` is position in stack. Don't confuse them.
- **User interaction** - `handle_orphaned_prs` reads from `$stdin` when prompting. Can't test without mocking.
- **Nil PRs** - A commit may not have a PR yet (`commit[:pr]` is nil). Always check before accessing PR fields.
- **Hash keys are symbols** - Config uses symbols (`:username`), GitHub responses are normalized to symbols (`:number`, `:title`).

## Don'ts

- **Don't add `puts`/`abort` to `stack.rb`** - All output goes in `lib/stk.rb`. Stack returns data or raises typed exceptions.
- **Don't use generic exceptions** - Use `ValidationError` for validation failures, `UpdateRollbackError` for update failures. Stk handles formatting.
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
