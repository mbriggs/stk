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
- Call Stack methods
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

All PR data is normalized to a consistent hash structure.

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
    ├── Git.dirty? → Git.stash (if needed)
    │
    ▼
Stack.update(dry_run:, force:)
    │
    ├── Git.fetch
    ├── Git.log → commits
    ├── Provider.list_prs → existing PRs
    ├── Git.push (atomic)
    ├── Provider.create_pr / update_pr
    └── returns { commits:, created_prs:, ... }
    │
    ▼
Stk.print_update_result(result)
    │
    ▼
Git.stash_pop (if stashed)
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

- **Testability**: Stack can be unit tested without capturing stdout
- **Separation of concerns**: Logic separate from presentation
- **Flexibility**: Could add JSON output, different formatters, etc.

### Why normalize PR data?

GitHub API responses are large and inconsistent. Normalizing to a small hash:
- Makes code cleaner (consistent field names)
- Reduces memory usage
- Documents expected fields explicitly

### Why atomic pushes?

`git push --atomic` ensures all branches push together or none do. Prevents partial state where some PRs update but others fail.

### Why validate all inputs?

Git commands can be vulnerable to injection. All refs, branches, and user inputs are validated against strict patterns before use.

## Error Handling

Errors flow up as exceptions:
- `Config::Error` - configuration problems
- `Git::Error` - git command failures
- `GitHubProvider::APIError` - API failures

CLI catches these and formats user-friendly messages with `abort`.

## File Summary

```
lib/
├── stk.rb                    # Entry points, output formatting (~310 lines)
└── stk/
    ├── cli.rb                # Argument parsing (~135 lines)
    ├── config.rb             # Configuration (~200 lines)
    ├── git.rb                # Git operations (~190 lines)
    ├── stack.rb              # Business logic (~550 lines)
    └── providers/
        └── github.rb         # GitHub API (~330 lines)
```
