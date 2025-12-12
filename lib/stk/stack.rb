# frozen_string_literal: true

require 'securerandom'
require_relative 'git'
require_relative 'log'

module Stk
  class Stack
    # Error raised for validation failures (wrong branch, collisions, etc.)
    class ValidationError < StandardError
      attr_reader :details

      def initialize(message, details: nil)
        super(message)
        @details = details
      end
    end

    # Error raised when update fails and rollback is attempted
    class UpdateRollbackError < StandardError
      attr_reader :original_error, :rollback_errors

      def initialize(original_error, rollback_errors = [])
        @original_error = original_error
        @rollback_errors = rollback_errors
        super(build_message)
      end

      private

      def build_message
        msg = "Update failed: #{@original_error.message}"
        if @rollback_errors.empty?
          msg += "\n\nRollback completed successfully."
        else
          msg += "\n\nRollback encountered errors:"
          @rollback_errors.each { |err| msg += "\n  - #{err}" }
        end
        msg
      end
    end

    # Tracks changes made during update for potential rollback
    class RollbackState
      attr_reader :pushed_branches, :created_prs, :base_changes

      def initialize
        @pushed_branches = []  # Branches that were newly pushed (no prior PR)
        @created_prs = []      # PRs we created: [[number, branch], ...]
        @base_changes = []     # Base refs we changed: [[pr_number, old_base], ...]
      end

      def add_pushed_branch(branch)
        @pushed_branches << branch
      end

      def add_created_pr(pr_number, branch)
        @created_prs << [pr_number, branch]
      end

      def add_base_change(pr_number, old_base)
        @base_changes << [pr_number, old_base]
      end

      def empty?
        @pushed_branches.empty? && @created_prs.empty? && @base_changes.empty?
      end
    end

    def initialize(config:, provider:)
      @config = config
      @provider = provider
    end

    STASH_MESSAGE = 'stk: auto-stash'

    def update(dry_run: false, force: false)
      Log.debug "update: dry_run=#{dry_run}, force=#{force}"
      check_not_on_pr_branch!
      Git.fetch(@config.remote)

      result_info = get_local_commits_with_wip_info
      local_commits = result_info[:commits]
      wip_commit = result_info[:wip_commit]

      if local_commits.empty?
        return { empty: true, wip_commit: wip_commit }
      end

      # Check for slug collisions
      check_collisions!(local_commits)

      # Fetch existing PRs
      open_prs = @provider.list_prs(state: 'open')
      our_prs = open_prs.select { |pr| pr[:head].start_with?(@config.branch_prefix + '/') }
      pr_by_branch = our_prs.to_h { |pr| [pr[:head], pr] }

      # Mark existing PRs on commits for dry-run display
      local_commits.each do |commit|
        commit[:existing_pr] = pr_by_branch[commit[:branch]]
      end

      # Find orphaned PRs
      local_branches = local_commits.map { |c| c[:branch] }
      orphaned = our_prs.reject { |pr| local_branches.include?(pr[:head]) }

      if dry_run
        return {
          empty: false,
          dry_run: true,
          commits: local_commits,
          orphaned: orphaned,
          wip_commit: wip_commit
        }
      end

      # Push all branches atomically
      refs = local_commits.map { |c| "#{c[:sha]}:refs/heads/#{c[:branch]}" }
      Log.debug "Pushing #{refs.size} branches atomically"
      Git.push(@config.remote, refs, force: true, atomic: true)

      # Track changes for potential rollback
      rollback_state = RollbackState.new

      begin
        # Track newly pushed branches (those without existing PRs)
        local_commits.each do |commit|
          unless pr_by_branch[commit[:branch]]
            rollback_state.add_pushed_branch(commit[:branch])
          end
        end

        # Check if stack was reordered
        reordered = commits_reordered?(local_commits, pr_by_branch)

        # If reordered, flatten all PRs to target branch first
        if reordered
          Log.debug "Stack was reordered, flattening PRs to #{@config.target_branch}"
          local_branches = local_commits.map { |c| c[:branch] }
          our_prs.each do |pr|
            next unless local_branches.include?(pr[:head])
            if pr[:base] != @config.target_branch
              Log.debug "Flattening PR ##{pr[:number]} to #{@config.target_branch}"
              rollback_state.add_base_change(pr[:number], pr[:base])
              @provider.update_pr(pr[:number], base: @config.target_branch)
            end
          end
        end

        # Create or update PRs
        prev_branch = @config.target_branch
        created_prs = []
        updated_prs = []

        local_commits.each do |commit|
          existing_pr = pr_by_branch[commit[:branch]]

          if existing_pr.nil?
            Log.debug "Creating PR: #{commit[:branch]} -> #{prev_branch}"
            pr = @provider.create_pr(
              base: prev_branch,
              head: commit[:branch],
              title: commit[:title],
              body: commit[:body] || ''
            )
            commit[:pr] = pr
            created_prs << [pr, commit]
            rollback_state.add_created_pr(pr[:number], commit[:branch])
          else
            if existing_pr[:base] != prev_branch
              Log.debug "Updating PR ##{existing_pr[:number]} base: #{existing_pr[:base]} -> #{prev_branch}"
              rollback_state.add_base_change(existing_pr[:number], existing_pr[:base])
              @provider.update_pr(existing_pr[:number], base: prev_branch)
              updated_prs << [existing_pr, prev_branch]
            end
            commit[:pr] = existing_pr
          end

          prev_branch = commit[:branch]
        end

        # Update PR bodies with stack info
        local_commits.each do |commit|
          new_body = format_body_with_stack(commit, local_commits)
          old_body = commit[:pr][:body] || ''
          if new_body != old_body
            @provider.update_pr(commit[:pr][:number], body: new_body)
          end
        end

        # Find orphaned PRs (Stk handles prompting and closing)
        orphaned = find_orphaned_prs(local_commits, our_prs)

        {
          empty: false,
          dry_run: false,
          commits: local_commits,
          created_prs: created_prs,
          updated_prs: updated_prs,
          orphaned: orphaned,
          reordered: reordered,
          wip_commit: wip_commit
        }
      rescue GitHubProvider::APIError => e
        Log.debug "API error, attempting rollback: #{e.message}"
        rollback_errors = perform_rollback(rollback_state)
        raise UpdateRollbackError.new(e, rollback_errors)
      end
    end

    def status
      Log.debug "status: fetching and building state"
      Git.fetch(@config.remote)

      local_commits = get_local_commits
      return { empty: true } if local_commits.empty?

      # Fetch PRs and match
      open_prs = @provider.list_prs(state: 'open')
      pr_by_branch = open_prs
        .select { |pr| pr[:head].start_with?(@config.branch_prefix + '/') }
        .to_h { |pr| [pr[:head], pr] }

      # For each commit, get PR status
      local_commits.each do |commit|
        pr = pr_by_branch[commit[:branch]]
        if pr
          pr_status = @provider.pr_status(pr[:number])
          commit[:pr] = pr
          commit[:checks] = pr_status[:checks]
          commit[:approved] = pr_status[:approved]
          commit[:mergeable] = pr_status[:mergeable]
        else
          commit[:pr] = nil
        end
      end

      { empty: false, commits: local_commits }
    end

    def merge(pr_number, wait: false)
      Log.debug "merge: PR ##{pr_number}, wait=#{wait}"
      Git.fetch(@config.remote)

      local_commits = get_local_commits
      open_prs = @provider.list_prs(state: 'open')
      pr_by_branch = open_prs
        .select { |pr| pr[:head].start_with?(@config.branch_prefix + '/') }
        .to_h { |pr| [pr[:head], pr] }

      # Find the PR
      target_pr = open_prs.find { |pr| pr[:number] == pr_number }
      unless target_pr
        begin
          pr = @provider.get_pr(pr_number)
          return { status: :already_merged } if pr[:merged]
          return { status: :closed } if pr[:state] == 'closed'
        rescue GitHubProvider::APIError
          # PR doesn't exist or we can't access it
        end
        return { status: :not_found }
      end

      commit_index = local_commits.find_index { |c| c[:branch] == target_pr[:head] }
      return { status: :not_in_stack } unless commit_index

      # Verify all PRs below are already merged
      (0...commit_index).each do |i|
        below_commit = local_commits[i]
        below_pr = pr_by_branch[below_commit[:branch]]
        if below_pr && below_pr[:state] == 'open'
          return {
            status: :blocked_by_pr,
            blocking_pr: below_pr,
            blocking_commit: below_commit
          }
        end
      end

      # Check PR is mergeable
      pr_status = @provider.pr_status(pr_number)

      unless pr_status[:checks] == :passing || pr_status[:checks] == :none
        return { status: :checks_failing, checks: pr_status[:checks] }
      end

      # Warning for not approved (non-fatal)
      not_approved = !pr_status[:approved]

      case pr_status[:mergeable]
      when :conflict
        return { status: :conflict }
      when :blocked
        return { status: :blocked }
      when false
        return { status: :mergeable_unknown }
      end

      # Perform merge action
      Log.debug "Performing merge action: #{@config.merge_action}"
      case @config.merge_action
      when 'comment'
        Log.debug "Commenting on PR ##{pr_number} with merge command"
        @provider.comment_pr(pr_number, @config.merge_comment)

        {
          status: :commented,
          branch: target_pr[:head],
          wait: wait,
          not_approved: not_approved
        }
      else # 'api'
        Log.debug "Merging PR ##{pr_number} via API (method: #{@config.merge_method})"
        @provider.merge_pr(pr_number, method: @config.merge_method)

        branch_deleted = begin
          Git.delete_remote_branch(@config.remote, target_pr[:head])
          true
        rescue Git::Error
          false
        end

        Git.fetch(@config.remote)
        rebase_result = safe_rebase_after_merge

        {
          status: :merged,
          branch: target_pr[:head],
          branch_deleted: branch_deleted,
          rebase_result: rebase_result,
          not_approved: not_approved
        }
      end
    end

    def rename(old_branch, new_branch)
      Log.debug "rename: #{old_branch} -> #{new_branch}"
      prefix = @config.branch_prefix

      # Normalize branch names - add prefix if not already fully qualified
      old_branch = "#{prefix}/#{old_branch}" unless old_branch.start_with?(prefix + '/')
      new_branch = "#{prefix}/#{new_branch}" unless new_branch.start_with?(prefix + '/')
      Log.debug "rename: normalized to #{old_branch} -> #{new_branch}"

      # Find PR for old branch
      Git.fetch(@config.remote)
      open_prs = @provider.list_prs(state: 'open')
      our_prs = open_prs.select { |p| p[:head].start_with?(prefix + '/') }
      pr = our_prs.find { |p| p[:head] == old_branch }
      return { status: :no_pr, branch: old_branch } unless pr

      # Check new branch doesn't already exist in stack
      if our_prs.any? { |p| p[:head] == new_branch }
        return { status: :branch_exists, branch: new_branch }
      end

      # Get the commit SHA from the old branch
      sha = Git.rev_parse("#{@config.remote}/#{old_branch}")

      # Push to new branch
      Git.push(@config.remote, "#{sha}:refs/heads/#{new_branch}", force: true)

      # Create new PR, close old PR (GitHub doesn't support changing head ref)
      new_pr = @provider.create_pr(
        base: pr[:base],
        head: new_branch,
        title: pr[:title],
        body: pr[:body]
      )

      @provider.comment_pr(pr[:number],
        "Renamed to ##{new_pr[:number]} (branch: #{new_branch})")
      @provider.close_pr(pr[:number])

      # Delete old remote branch
      Git.delete_remote_branch(@config.remote, old_branch)

      # Update other PRs in stack that reference the old PR
      updated_prs = update_stack_references(our_prs, pr[:number], new_pr[:number], old_branch, new_branch)

      {
        status: :success,
        old_branch: old_branch,
        new_branch: new_branch,
        old_pr: pr,
        new_pr: new_pr,
        updated_prs: updated_prs
      }
    end

    def check_merge_status(pr_number)
      pr = @provider.get_pr(pr_number)
      {
        merged: pr[:merged],
        closed: pr[:state] == 'closed' && !pr[:merged]
      }
    end

    def post_merge_cleanup(branch)
      branch_deleted = begin
        Git.delete_remote_branch(@config.remote, branch)
        true
      rescue Git::Error
        false
      end

      Git.fetch(@config.remote)
      rebase_result = safe_rebase_after_merge

      {
        branch: branch,
        branch_deleted: branch_deleted,
        rebase_result: rebase_result
      }
    end

    private

    def safe_rebase_after_merge
      Git.rebase("#{@config.remote}/#{@config.target_branch}")
      { status: :success }
    rescue Git::Error
      { status: :failed }
    end

    def perform_rollback(state)
      return [] if state.empty?

      errors = []
      Log.debug "Rolling back: #{state.created_prs.size} PRs, #{state.base_changes.size} base changes, #{state.pushed_branches.size} branches"

      # 1. Close any PRs we created (in reverse order)
      state.created_prs.reverse.each do |pr_number, branch|
        begin
          Log.debug "Rollback: closing PR ##{pr_number}"
          @provider.comment_pr(pr_number, "Closing: rollback due to update failure")
          @provider.close_pr(pr_number)
        rescue GitHubProvider::APIError => e
          errors << "Failed to close PR ##{pr_number}: #{e.message}"
        end
      end

      # 2. Restore original base refs for PRs we modified
      state.base_changes.reverse.each do |pr_number, old_base|
        # Skip if this PR was one we created (already closed)
        next if state.created_prs.any? { |num, _| num == pr_number }

        begin
          Log.debug "Rollback: restoring PR ##{pr_number} base to #{old_base}"
          @provider.update_pr(pr_number, base: old_base)
        rescue GitHubProvider::APIError => e
          errors << "Failed to restore PR ##{pr_number} base to #{old_base}: #{e.message}"
        end
      end

      # 3. Delete all branches we pushed that didn't have PRs before
      #    This includes branches where PR creation failed
      state.pushed_branches.each do |branch|
        begin
          Log.debug "Rollback: deleting branch #{branch}"
          Git.delete_remote_branch(@config.remote, branch)
        rescue Git::Error => e
          errors << "Failed to delete branch #{branch}: #{e.message}"
        end
      end

      errors
    end

    def get_local_commits
      result = get_local_commits_with_wip_info
      result[:commits]
    end

    def get_local_commits_with_wip_info
      range = "#{@config.remote}/#{@config.target_branch}..HEAD"
      all_commits = Git.log(range, reverse: true)
      Log.debug "Found #{all_commits.size} total commits in #{range}"

      # Find first WIP commit (if any) - we stop there
      wip_index = all_commits.find_index { |c| wip_commit?(c[:title]) }
      wip_commit = wip_index ? all_commits[wip_index] : nil
      Log.debug "WIP commit at index #{wip_index}" if wip_index

      commits = if wip_index
        wip_index == 0 ? [] : all_commits[0...wip_index]
      else
        all_commits
      end

      commits.each_with_index do |commit, index|
        slug = slugify(commit[:title])
        branch_name = "#{@config.branch_prefix}/#{slug}"

        # Git branch names have a ~256 char limit; be conservative
        if branch_name.length > 200
          raise ValidationError.new(
            "Branch name too long (#{branch_name.length} chars): #{branch_name[0..60]}...",
            details: { type: :branch_too_long, branch: branch_name, length: branch_name.length }
          )
        end

        commit[:branch] = branch_name
        commit[:index] = index
        Log.debug "Commit #{index}: #{commit[:sha][0..7]} -> #{branch_name}"
      end

      { commits: commits, wip_commit: wip_commit }
    end

    def wip_commit?(title)
      return false if title.nil?
      # Match "wip", "WIP:", "wip " etc. but not "Wipe", "Wippy"
      title.strip =~ /^wip(\s|:|$)/i
    end

    def check_not_on_pr_branch!
      current = Git.current_branch
      return if current.nil? || current.empty?

      # Check if we're on a stk-managed branch (user/target/slug pattern)
      if current.start_with?(@config.branch_prefix + '/')
        raise ValidationError.new(
          "Cannot run from PR branch: #{current}",
          details: { type: :on_pr_branch, branch: current }
        )
      end
    end

    def commits_reordered?(local_commits, pr_by_branch)
      # Get list of existing PRs that match local commits, in local commit order
      existing_prs = local_commits
        .map { |c| pr_by_branch[c[:branch]] }
        .compact

      return false if existing_prs.size < 2

      # Check if the PR base chain matches the expected order
      expected_base = @config.target_branch
      existing_prs.each do |pr|
        return true if pr[:base] != expected_base
        expected_base = pr[:head]
      end

      false
    end

    def check_collisions!(commits)
      branches = commits.map { |c| c[:branch] }
      return if branches.uniq.length == branches.length

      duplicates = branches.group_by(&:itself)
        .select { |_, v| v.size > 1 }
        .keys
      raise ValidationError.new(
        "Branch name collision: #{duplicates.join(', ')}",
        details: { type: :collision, duplicates: duplicates, commit_count: commits.size }
      )
    end

    def find_orphaned_prs(local_commits, our_prs)
      local_branches = local_commits.map { |c| c[:branch] }
      our_prs.reject { |pr| local_branches.include?(pr[:head]) }
    end

    def close_orphaned_pr(pr)
      @provider.comment_pr(pr[:number], "Closing: commit no longer in stack")
      @provider.close_pr(pr[:number])
      begin
        Git.delete_remote_branch(@config.remote, pr[:head])
        true
      rescue Git::Error
        false
      end
    end

    def update_stack_references(our_prs, old_pr_number, new_pr_number, old_branch, new_branch)
      # Find PRs that might reference the renamed PR in their body
      related_prs = our_prs.reject { |p| p[:number] == old_pr_number }
      updated = []

      related_prs.each do |related_pr|
        body = related_pr[:body] || ''
        next unless body.include?("##{old_pr_number}") || body.include?(old_branch)

        # Replace references to old PR with new PR
        # Use negative lookahead to avoid replacing #12 in #123
        new_body = body
          .gsub(/##{old_pr_number}(?!\d)/, "##{new_pr_number}")
          .gsub(old_branch, new_branch)

        if new_body != body
          @provider.update_pr(related_pr[:number], body: new_body)
          updated << related_pr[:number]
        end
      end

      updated
    end

    def slugify(title)
      # Handle nil/empty
      return "untitled-#{SecureRandom.hex(4)}" if title.nil? || title.strip.empty?

      title
        .unicode_normalize(:nfkd)           # Decompose unicode (é -> e + combining accent)
        .encode('ASCII', fallback: ->(_) { '' })  # Drop non-ASCII
        .downcase
        .gsub(/[^a-z0-9\s-]/, '')           # Remove special chars
        .gsub(/\s+/, '-')                   # Spaces to dashes
        .gsub(/-+/, '-')                    # Collapse multiple dashes
        .gsub(/^-|-$/, '')                  # Trim leading/trailing dashes
        .slice(0, 50)                       # Limit length
        .then { |s| s.empty? ? "untitled-#{SecureRandom.hex(4)}" : s }
    end

    def format_body_with_stack(commit, all_commits)
      # Don't add stack section if only one commit
      return commit[:body] || '' if all_commits.size <= 1

      stack_md = format_stack_markdown(commit, all_commits)
      body = commit[:body]&.strip || ''

      if body.empty?
        "**Stack**:\n#{stack_md}"
      else
        "#{body}\n\n---\n\n**Stack**:\n#{stack_md}"
      end
    end

    def format_stack_markdown(current_commit, all_commits)
      lines = []

      # Display top-to-bottom (reverse of internal order)
      all_commits.reverse.each do |commit|
        is_current = commit[:sha] == current_commit[:sha]
        suffix = is_current ? ' ⬅' : ''

        if commit[:pr]
          # PR exists - include link
          pr_url = "https://github.com/#{@config.owner}/#{@config.repo}/pull/#{commit[:pr][:number]}"
          lines << "- [##{commit[:pr][:number]}](#{pr_url}) #{commit[:title]}#{suffix}"
        else
          # No PR yet - just show title
          lines << "- #{commit[:title]}#{suffix}"
        end
      end

      lines << ""
      lines << "⚠️ *Part of a stack created by [stk](https://github.com/mbriggs/stk). Do not merge manually using the UI.*"

      lines.join("\n")
    end
  end
end
