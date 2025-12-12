# Architecture

## Overview

stk is organized into layers with clear responsibilities:

```
bin/stk              Entry point
    │
    ▼
lib/stk/cli.rb       Argument parsing, error handling
    │
    ▼
lib/stk.rb           Entry points, orchestration, output formatting
    │
    ▼
lib/stk/stack.rb     Business logic, returns data
    │
    ├─────────────────────┐
    ▼                     ▼
lib/stk/git.rb       lib/stk/providers/github.rb
Git operations       GitHub API client
    │
    ▼
lib/stk/config.rb
Configuration loading
```

## Module Responsibilities

### `Stk` (lib/stk.rb)

The application facade. Entry point methods that:
- Load configuration
- Build dependencies (Stack, Provider)
- Stash uncommitted changes before operations (auto-restore after)
- Call Stack methods
- Handle orphaned PR prompting (interactive user input)
- Format and print output
- Handle user-facing errors

```ruby
module Stk
  extend self

  def status    # Stk.status
  def update    # Stk.update(dry_run:, force:)
  def merge     # Stk.merge(pr_number, wait:)
  def rename    # Stk.rename(old_branch, new_branch)
end
```

All terminal output (`puts`, `abort`, `warn`) happens here. Stack returns data; Stk formats it.

### `Stk::CLI` (lib/stk/cli.rb)

Handles command-line interface:
- Parses ARGV
- Routes to Stk methods
- Catches exceptions and formats error messages
- Prints help text

Thin layer - just parsing and delegation.

### `Stk::Stack` (lib/stk/stack.rb)

Core business logic. All methods return data hashes instead of printing.

```ruby
class Stack
  def status   # Returns { empty: bool, commits: [...] }
  def update   # Returns { commits: [...], created_prs: [...], ... }
  def merge    # Returns { status: :merged|:conflict|..., ... }
  def rename   # Returns { status: :success|:no_pr|..., ... }
end
```

Coordinates between Git and GitHub provider. Contains the key algorithms.

**Inner classes:**
- `ValidationError` - Raised for validation failures (branch collisions, invalid input)
- `UpdateRollbackError` - Raised when update fails after partial changes, includes rollback info
- `RollbackState` - Tracks changes during update for atomic rollback on failure (pushed branches, created PRs, base changes)

### `Stk::Git` (lib/stk/git.rb)

Wrapper around git CLI. Class methods for git operations:

```ruby
module Git
  def self.log(range, reverse:)
  def self.push(remote, refs, force:, atomic:)
  def self.fetch(remote)
  def self.rebase(onto)
  # ...
end
```

All inputs are validated against `VALID_REF_PATTERN` to prevent command injection.

### `Stk::GitHubProvider` (lib/stk/providers/github.rb)

GitHub API client. Handles:
- HTTP requests with retries
- Response parsing and normalization
- Error handling (rate limits, auth, validation)

```ruby
class GitHubProvider
  def list_prs(state:)
  def get_pr(number)
  def create_pr(base:, head:, title:, body:)
  def update_pr(number, base:, title:, body:)
  def pr_status(number)  # checks, approval, mergeable
  def merge_pr(number, method:)
  # ...
end
```

All PR data is normalized to a consistent hash structure with symbol keys.

### `Stk::Log` (lib/stk/log.rb)

Debug logging utility. Enabled via `STK_DEBUG=1` environment variable.

```ruby
module Log
  def self.debug(message)     # General debug output
  def self.debug_git(cmd)     # Git command logging
  def self.debug_api(method, path)  # API call logging
end
```

### `Stk::Config` (lib/stk/config.rb)

Configuration loading and validation:
- Loads `~/.stkrc` (user config)
- Loads `.stk.yml` (repo config)
- Auto-detects: username, token, owner/repo, target branch
- Validates all settings

## Data Flow

### Update Flow

```
CLI.run(["update"])
    │
    ▼
Stk.update(dry_run: false, force: false)
    │
    ├── Git.dirty? → Git.stash (if uncommitted changes)
    │
    ▼
Stack.update(dry_run:)
    │
    ├── Git.fetch
    ├── Git.log → commits (stop at WIP)
    ├── Provider.list_prs → existing PRs
    ├── Detect reordering → flatten if needed
    ├── Git.push (atomic, force)
    ├── Provider.create_pr / update_pr (with rollback tracking)
    └── returns { commits:, created_prs:, orphaned:, ... }
    │
    ▼
Stk.handle_orphaned_prs(orphaned, force:)
    │
    ├── If force: auto-close all
    └── Else: prompt user via $stdin (if TTY)
    │
    ▼
Stk.print_update_result(result)
    │
    ▼
Git.stash_pop (if stashed, with error recovery)
```

### Status Flow

```
Stk.status
    │
    ▼
Stack.status
    │
    ├── Git.fetch
    ├── Git.log → commits
    ├── Provider.list_prs → match to commits
    ├── Provider.pr_status (for each) → checks, approval, mergeable
    └── returns { commits: [...with status...] }
    │
    ▼
Stk formats and prints status table
```

## Design Decisions

### Why `extend self` on Stk?

Simple entry points without instantiation. Reads naturally: `Stk.update`, `Stk.status`.

### Why Stack returns data instead of printing?

Testability (no stdout capture needed), separation of concerns, and flexibility (could add JSON output later).

### Why normalize PR data?

GitHub API responses are large and inconsistent. Normalizing to a small hash makes code cleaner, reduces memory, and documents expected fields explicitly.

### Why atomic pushes?

`git push --atomic --force` ensures all branches push together or none do. Force is needed because branches are rebased. Atomic prevents partial state where some PRs update but others fail.

### Why rollback on failure?

During update, multiple GitHub API calls happen in sequence. If one fails mid-way, the stack would be in an inconsistent state. `RollbackState` tracks:
- Branches pushed (will delete on rollback)
- PRs created (will close on rollback)
- Base changes made (will restore on rollback)

On API failure, `perform_rollback` reverses all changes in reverse order.

### Why validate all inputs?

Git commands can be vulnerable to injection. All refs, branches, and user inputs are validated against strict patterns before use.

## Error Handling

Errors flow up as typed exceptions:

| Exception | Source | Description |
|-----------|--------|-------------|
| `Config::Error` | config.rb | Configuration problems (missing token, invalid settings) |
| `Git::Error` | git.rb | Git command failures |
| `GitHubProvider::APIError` | github.rb | API failures (auth, rate limits, validation) |
| `GitHubProvider::ParseError` | github.rb | Response parsing failures (subclass of APIError) |
| `Stack::ValidationError` | stack.rb | Validation failures (collisions, branch too long) |
| `Stack::UpdateRollbackError` | stack.rb | Update failed after partial changes, includes rollback details |

**Exception flow:**
1. Stack/Git/Provider raise typed exceptions
2. `Stk` module catches and formats with `print_*_error` helpers
3. CLI has redundant catch as safety net

## File Summary

```
lib/
├── stk.rb                    # Entry points, output formatting
└── stk/
    ├── cli.rb                # Argument parsing
    ├── config.rb             # Configuration loading
    ├── git.rb                # Git operations
    ├── log.rb                # Debug logging (STK_DEBUG=1)
    ├── stack.rb              # Business logic, core algorithms
    └── providers/
        └── github.rb         # GitHub API client
```
