# frozen_string_literal: true

require_relative 'stk/log'
require_relative 'stk/config'
require_relative 'stk/git'
require_relative 'stk/providers/github'
require_relative 'stk/stack'

module Stk
  extend self

  def status
    Log.debug "Stk.status called"
    config = load_config
    stack = build_stack(config)
    result = stack.status

    if result[:empty]
      puts "No commits ahead of #{config.remote}/#{config.target_branch}"
      return
    end

    commits = result[:commits]

    puts ""
    puts "Stack (#{commits.size} commits):"
    puts ""

    commits.reverse.each_with_index do |commit, display_index|
      below_index = commits.size - display_index - 2

      if commit[:pr]
        checks_icon = case commit[:checks]
          when :passing then "\e[32m✓\e[0m"
          when :failing then "\e[31m✗\e[0m"
          when :pending then "\e[33m○\e[0m"
          else "-"
        end

        approved_icon = commit[:approved] ? "\e[32m✓\e[0m" : "\e[33m○\e[0m"

        merge_icon = case commit[:mergeable]
          when true then "\e[32m✓\e[0m"
          when :conflict then "\e[31m!\e[0m"
          when :blocked then "\e[31m⊘\e[0m"
          else "\e[33m○\e[0m"
        end

        stack_ok = if below_index < 0
          true
        else
          commits[0..below_index].all? { |c| c[:pr] && c[:mergeable] == true }
        end
        stack_icon = stack_ok ? "\e[32m✓\e[0m" : "\e[33m○\e[0m"

        pr_url = "https://github.com/#{config.owner}/#{config.repo}/pull/#{commit[:pr][:number]}"
        puts "[#{checks_icon}#{approved_icon}#{merge_icon}#{stack_icon}] ##{commit[:pr][:number]}: #{commit[:title]}"
        puts "     #{pr_url}"
      else
        puts "[----] (no PR): #{commit[:title]}"
      end
    end

    puts ""
    puts "Legend: [checks|approved|mergeable|stack]"
  rescue Config::Error => e
    print_config_error(e)
    raise SystemExit.new(1)
  rescue Git::Error => e
    print_git_error(e)
    raise SystemExit.new(1)
  rescue GitHubProvider::APIError => e
    print_api_error(e, config)
    raise SystemExit.new(1)
  end

  def update(dry_run: false, force: false)
    Log.debug "Stk.update called: dry_run=#{dry_run}, force=#{force}"
    config = load_config
    stack = build_stack(config)

    stashed = false
    if Git.dirty?
      puts "Stashing uncommitted changes..."
      Git.stash
      stashed = true
    end

    begin
      result = stack.update(dry_run: dry_run, force: force)

      # Handle orphaned PRs (prompting happens here, not in Stack)
      unless result[:empty] || dry_run
        orphan_results = handle_orphaned_prs(stack, result[:orphaned], force: force)
        result[:orphaned] = orphan_results
      end

      print_update_result(result, config, dry_run)
    rescue Stack::ValidationError => e
      print_validation_error(e, config)
      raise SystemExit.new(1)
    rescue Stack::UpdateRollbackError => e
      print_rollback_error(e, config)
      raise SystemExit.new(1)
    ensure
      if stashed
        puts "Restoring stashed changes..."
        begin
          Git.stash_pop(expected_message: Stack::STASH_MESSAGE)
        rescue Git::Error => e
          puts ""
          puts "\e[33mWarning: Could not automatically restore stashed changes.\e[0m"
          puts "Error: #{e.message}"
          puts ""
          puts "Your changes are still in the stash. To restore them manually:"
          puts "  git stash list   # Find the entry with '#{Stack::STASH_MESSAGE}'"
          puts "  git stash pop    # Or: git stash pop stash@{N}"
          puts ""
          puts "If there are conflicts, you may need to resolve them."
        end
      end
    end
  rescue Config::Error => e
    print_config_error(e)
    raise SystemExit.new(1)
  rescue Git::Error => e
    print_git_error(e)
    raise SystemExit.new(1)
  end

  def merge(pr_number, wait: false)
    Log.debug "Stk.merge called: PR ##{pr_number}, wait=#{wait}"
    config = load_config
    stack = build_stack(config)
    result = stack.merge(pr_number, wait: wait)

    case result[:status]
    when :already_merged
      abort "PR ##{pr_number} is already merged"
    when :closed
      abort "PR ##{pr_number} is closed"
    when :not_found
      abort "PR ##{pr_number} not found in open PRs"
    when :not_in_stack
      abort "PR ##{pr_number} is not in current stack\n\n" \
            "This can happen if you amended the commit title (changing the branch name).\n" \
            "Run 'stk status' to see your current PRs."
    when :blocked_by_pr
      abort "Cannot merge PR ##{pr_number}: PR ##{result[:blocking_pr][:number]} " \
            "(#{result[:blocking_commit][:title]}) must be merged first"
    when :checks_failing
      pr_url = "https://github.com/#{config.owner}/#{config.repo}/pull/#{pr_number}"
      abort "Cannot merge: checks are not passing (#{result[:checks]})\n\n" \
            "View details: #{pr_url}"
    when :conflict
      pr_url = "https://github.com/#{config.owner}/#{config.repo}/pull/#{pr_number}"
      abort "Cannot merge: has conflicts\n\n" \
            "Resolve conflicts locally:\n" \
            "  git fetch #{config.remote}\n" \
            "  git rebase #{config.remote}/#{config.target_branch}\n" \
            "  # resolve conflicts\n" \
            "  stk update\n\n" \
            "Or view on GitHub: #{pr_url}"
    when :blocked
      pr_url = "https://github.com/#{config.owner}/#{config.repo}/pull/#{pr_number}"
      abort "Cannot merge: blocked by required status checks or reviews\n\n" \
            "View details: #{pr_url}"
    when :mergeable_unknown
      abort "Cannot merge: mergeable state unknown (GitHub is still computing). Try again in a moment."
    when :commented
      warn "Warning: PR not approved" if result[:not_approved]
      puts "Posted '#{config.merge_comment}' to PR ##{pr_number}"
      if result[:wait]
        puts "Waiting for merge to complete..."
        wait_result = wait_for_merge(stack, pr_number, branch: result[:branch], timeout: 300)
        print_wait_result(wait_result, pr_number, config)
      else
        puts "Merge bot will process. Run 'stk status' to check progress."
        puts "Use --wait to poll until merge completes."
      end
      puts "Done! Run 'stk status' to see updated stack."
    when :merged
      warn "Warning: PR not approved" if result[:not_approved]
      puts "Merged PR ##{pr_number}"
      if result[:branch_deleted]
        puts "Deleted remote branch: #{result[:branch]}"
      else
        puts "Note: Remote branch #{result[:branch]} already deleted or inaccessible"
      end
      puts ""
      puts "Updating local branch..."
      print_rebase_result(result[:rebase_result], pr_number, config)
      puts "Done! Run 'stk status' to see updated stack."
    end
  rescue Config::Error => e
    print_config_error(e)
    raise SystemExit.new(1)
  rescue Git::Error => e
    print_git_error(e)
    raise SystemExit.new(1)
  rescue GitHubProvider::APIError => e
    print_api_error(e, config)
    raise SystemExit.new(1)
  end

  def rename(old_branch, new_branch)
    Log.debug "Stk.rename called: #{old_branch} -> #{new_branch}"
    config = load_config
    stack = build_stack(config)
    result = stack.rename(old_branch, new_branch)

    case result[:status]
    when :no_pr
      abort "No PR found for branch: #{result[:branch]}"
    when :branch_exists
      abort "Branch already exists: #{result[:branch]}"
    when :success
      puts "Created branch: #{result[:new_branch]}"
      puts "Created new PR ##{result[:new_pr][:number]}"
      puts "Closed old PR ##{result[:old_pr][:number]}"
      puts "Deleted old branch: #{result[:old_branch]}"
      result[:updated_prs].each do |pr_number|
        puts "Updated references in PR ##{pr_number}"
      end
      puts ""
      puts "Renamed: #{result[:old_branch]} → #{result[:new_branch]}"
      puts "New PR: ##{result[:new_pr][:number]}"
    end
  rescue Config::Error => e
    print_config_error(e)
    raise SystemExit.new(1)
  rescue Git::Error => e
    print_git_error(e)
    raise SystemExit.new(1)
  rescue GitHubProvider::APIError => e
    print_api_error(e, config)
    raise SystemExit.new(1)
  end

  private

  def load_config
    Config.load
  end

  def build_stack(config)
    provider = GitHubProvider.new(
      owner: config.owner,
      repo: config.repo,
      token: config.github_token
    )
    Stack.new(config: config, provider: provider)
  end

  def wait_for_merge(stack, pr_number, branch:, timeout: 300)
    start_time = Time.now
    loop do
      status = stack.check_merge_status(pr_number)

      if status[:merged]
        puts ""
        puts "PR ##{pr_number} merged!"
        cleanup = stack.post_merge_cleanup(branch)
        return {
          status: :merged,
          branch: cleanup[:branch],
          branch_deleted: cleanup[:branch_deleted],
          rebase_result: cleanup[:rebase_result]
        }
      end

      return { status: :closed } if status[:closed]

      if Time.now - start_time > timeout
        return { status: :timeout, timeout: timeout }
      end

      print "."
      $stdout.flush
      sleep 5
    end
  end

  def handle_orphaned_prs(stack, orphaned, force:)
    return [] if orphaned.empty?

    puts ""
    results = []
    orphaned.each do |pr|
      action = if force
        puts "Orphaned PR ##{pr[:number]}: #{pr[:title]}"
        puts "  Branch: #{pr[:head]}"
        puts "  Auto-closing (--force)"
        stack.close_orphaned_pr(pr)
        puts "  Closed PR ##{pr[:number]}"
        :auto_closed
      elsif !$stdin.tty?
        :skipped
      else
        puts "Orphaned PR ##{pr[:number]}: #{pr[:title]}"
        puts "  Branch: #{pr[:head]}"
        print "  Close this PR? [y/n]: "
        response = $stdin.gets&.chomp&.downcase
        if response == 'y'
          stack.close_orphaned_pr(pr)
          puts "  Closed PR ##{pr[:number]}"
          :closed
        else
          :skipped
        end
      end

      results << [pr, action]
    end

    results
  end

  def print_update_result(result, config, dry_run)
    if result[:empty]
      if result[:wip_commit]
        puts "First commit is WIP: #{result[:wip_commit][:title]}"
        puts "No PRs will be created until WIP is removed."
      else
        puts "No commits ahead of #{config.remote}/#{config.target_branch}"
      end
      return
    end

    if result[:wip_commit]
      puts "Stopping at WIP commit: #{result[:wip_commit][:title]}"
      puts "Processing #{result[:commits].size} commit(s) before WIP."
      puts ""
    end

    if dry_run
      puts "Dry run - would perform the following actions:"
      puts ""
      result[:commits].each do |commit|
        if commit[:existing_pr]
          puts "  Update PR ##{commit[:existing_pr][:number]}: #{commit[:title]}"
          puts "    Branch: #{commit[:branch]}"
        else
          puts "  Create PR: #{commit[:title]}"
          puts "    Branch: #{commit[:branch]}"
        end
      end
      result[:orphaned].each do |pr|
        puts "  Orphaned PR ##{pr[:number]}: #{pr[:title]}"
      end
      return
    end

    puts "Pushing #{result[:commits].size} branch(es)..."

    if result[:reordered]
      puts "Stack reordered - rebasing PRs to #{config.target_branch}..."
    end

    result[:created_prs].each do |pr, commit|
      puts "Created PR ##{pr[:number]}: #{commit[:title]}"
    end

    result[:updated_prs].each do |pr, prev_branch|
      puts "Updated PR ##{pr[:number]} base → #{prev_branch}"
    end

    # Orphan results - only show skipped ones here (closed ones already printed during prompting)
    skipped = result[:orphaned].select { |_, action| action == :skipped }
    if skipped.any?
      puts ""
      skipped.each do |pr, _|
        puts "Orphaned PR ##{pr[:number]}: #{pr[:title]}"
        puts "  Branch: #{pr[:head]}"
        puts "  Skipping (not a TTY, use --force to auto-close)"
      end
    end

    puts ""
    puts "Stack (#{result[:commits].size} PR#{'s' if result[:commits].size != 1}):"
    puts ""

    result[:commits].reverse.each do |commit|
      if commit[:pr]
        pr_url = "https://github.com/#{config.owner}/#{config.repo}/pull/#{commit[:pr][:number]}"
        puts "  ##{commit[:pr][:number]}: #{commit[:title]}"
        puts "       #{pr_url}"
      else
        puts "  (no PR): #{commit[:title]}"
      end
    end

    puts ""
    puts "Run 'stk status' to see CI/review status."
  end

  def print_wait_result(wait_result, pr_number, config)
    case wait_result[:status]
    when :merged
      puts ""
      puts "PR ##{pr_number} merged!"
      if wait_result[:branch_deleted]
        puts "Deleted remote branch: #{wait_result[:branch]}"
      end
      print_rebase_result(wait_result[:rebase_result], pr_number, config)
    when :closed
      abort "PR ##{pr_number} was closed without merging"
    when :timeout
      abort "Timeout waiting for PR ##{pr_number} to merge (#{wait_result[:timeout]}s)"
    end
  end

  def print_rebase_result(rebase_result, pr_number, config)
    return if rebase_result.nil? || rebase_result[:status] == :success

    if rebase_result[:status] == :failed
      puts ""
      puts "\e[33mWarning: Local rebase failed after merge.\e[0m"
      puts ""
      puts "PR ##{pr_number} was successfully merged on GitHub, but your local"
      puts "branch could not be automatically rebased. This usually happens when"
      puts "you have local changes that conflict with the merged code."
      puts ""
      puts "To fix this manually:"
      puts "  1. Run: git rebase --abort    (if rebase is in progress)"
      puts "  2. Run: git fetch #{config.remote}"
      puts "  3. Run: git rebase #{config.remote}/#{config.target_branch}"
      puts "  4. Resolve any conflicts, then: git rebase --continue"
      puts ""
      puts "Or to reset to remote state:"
      puts "  git reset --hard #{config.remote}/#{config.target_branch}"
      puts ""
    end
  end

  def print_rollback_error(error, config)
    puts ""
    puts "\e[31mUpdate failed: #{error.original_error.message}\e[0m"
    puts ""

    if error.rollback_errors.empty?
      puts "Rollback completed successfully - no partial changes remain."
    else
      puts "\e[33mRollback encountered errors:\e[0m"
      error.rollback_errors.each do |err|
        puts "  - #{err}"
      end
      puts ""
      puts "Some changes may remain. Run 'stk status' to check current state."
    end

    puts ""
    puts "To retry:"
    puts "  stk update"
    puts ""
    puts "If the problem persists, check:"
    puts "  - GitHub API rate limits: https://api.github.com/rate_limit"
    puts "  - Repository permissions"
    puts "  - Network connectivity"
  end

  def print_validation_error(error, config)
    details = error.details || {}

    puts ""
    puts "\e[31mError: #{error.message}\e[0m"
    puts ""

    case details[:type]
    when :on_pr_branch
      puts "You're on a stk-managed PR branch. Switch to your working branch first."
      puts ""
      puts "To fix:"
      puts "  git checkout <your-working-branch>"
      puts ""
      puts "Or to see your local branches:"
      puts "  git branch"

    when :collision
      count = details[:commit_count] || 10
      puts "Two or more commits have titles that produce the same branch name."
      puts ""
      puts "To fix, amend one commit to have a different title:"
      puts ""
      puts "  git rebase -i HEAD~#{count}"
      puts "  # Change 'pick' to 'reword' for one of the conflicting commits"
      puts "  # Save and edit the commit message"

    when :branch_too_long
      puts "Consider using a shorter commit title."
      puts ""
      puts "You can also configure a shorter username or target_branch in ~/.stkrc"

    else
      # Generic fallback
      puts "Please fix the issue and try again."
    end
  end

  def print_api_error(error, config)
    puts ""
    puts "\e[31mGitHub API error: #{error.message}\e[0m"
    puts ""

    case error.status
    when 401
      puts "Your GitHub token may be invalid or expired."
      puts ""
      puts "To fix:"
      puts "  1. Generate a new token at: https://github.com/settings/tokens"
      puts "  2. Set it: export GITHUB_TOKEN=ghp_xxx"
      puts "  3. Or update ~/.stkrc with: github_token: ghp_xxx"
    when 403
      puts "Access forbidden. This could be:"
      puts "  - Rate limit exceeded"
      puts "  - Insufficient token permissions"
      puts "  - Repository access restrictions"
      puts ""
      puts "Check rate limit: https://api.github.com/rate_limit"
      puts "Token needs 'repo' scope for private repositories."
    when 404
      puts "Resource not found. Check that:"
      puts "  - The repository exists: #{config.owner}/#{config.repo}"
      puts "  - Your token has access to this repository"
      puts "  - The PR number is correct (if applicable)"
    when 422
      puts "Validation failed. The request was understood but couldn't be processed."
      puts "This often happens when:"
      puts "  - A branch doesn't exist"
      puts "  - PR base/head branches are invalid"
      puts "  - Required fields are missing"
    when 429
      puts "Rate limit exceeded."
      puts ""
      puts "Wait a few minutes and try again, or check:"
      puts "  https://api.github.com/rate_limit"
    else
      puts "An unexpected error occurred with the GitHub API."
      puts ""
      puts "If this persists, check:"
      puts "  - GitHub status: https://www.githubstatus.com"
      puts "  - Your network connectivity"
    end
  end

  def print_git_error(error)
    puts ""
    puts "\e[31mGit error: #{error.message}\e[0m"
    puts ""
    puts "This may indicate:"
    puts "  - You're not in a git repository"
    puts "  - The remote doesn't exist"
    puts "  - Network connectivity issues"
    puts "  - Local git configuration problems"
    puts ""
    puts "Try running 'git status' to check your repository state."
  end

  def print_config_error(error)
    puts ""
    puts "\e[31mConfiguration error: #{error.message}\e[0m"
    puts ""
    puts "Check your configuration files:"
    puts "  - ~/.stkrc (user config)"
    puts "  - .stk.yml (repo config)"
    puts ""
    puts "Required settings:"
    puts "  - GitHub token (GITHUB_TOKEN env var or github_token in config)"
    puts "  - Username (auto-detected from gh CLI or git config)"
  end
end
