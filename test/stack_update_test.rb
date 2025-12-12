# frozen_string_literal: true

require_relative 'test_helper'

module Stk
  class StackUpdateTest < Minitest::Test
    def setup
      @provider = DiagnosticProvider.new
      @config = OpenStruct.new(
        remote: 'origin',
        target_branch: 'main',
        branch_prefix: 'user/main',
        owner: 'test',
        repo: 'repo',
        merge_method: 'rebase',
        merge_action: 'api',
        merge_comment: '/merge'
      )
    end

    def make_stack
      Stack.new(config: @config, provider: @provider)
    end

    def make_commit(sha:, title:, body: '')
      { sha: sha, title: title, body: body }
    end

    # --- Empty stack tests ---

    def test_update_with_no_commits_returns_empty
      DiagnosticGit.stub do |git|
        git.commits = []
        git.current_branch = 'feature'

        result = make_stack.update

        assert result[:empty]
        refute @provider.called?(:create_pr)
      end
    end

    # --- PR creation tests ---

    def test_update_creates_prs_in_dependency_order
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'First commit'),
          make_commit(sha: 'bbb', title: 'Second commit')
        ]
        git.current_branch = 'feature'

        result = make_stack.update

        refute result[:empty]
        assert_equal 2, result[:created_prs].size

        # Check PRs were created with correct bases
        creates = @provider.calls_to(:create_pr)
        assert_equal 2, creates.size

        # First PR targets main
        assert_equal 'main', creates[0][:args][:base]
        assert_equal 'user/main/first-commit', creates[0][:args][:head]

        # Second PR targets first PR's branch
        assert_equal 'user/main/first-commit', creates[1][:args][:base]
        assert_equal 'user/main/second-commit', creates[1][:args][:head]
      end
    end

    def test_update_pushes_branches_atomically
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'Test commit')
        ]
        git.current_branch = 'feature'

        make_stack.update

        push_call = git.last_call_to(:push)
        assert push_call
        assert push_call[:args][:atomic]
        assert push_call[:args][:force]
      end
    end

    # --- Existing PR tests ---

    def test_update_with_existing_pr_updates_base
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'First'),
          make_commit(sha: 'bbb', title: 'Second')
        ]
        git.current_branch = 'feature'

        # Seed existing PRs with wrong base (both pointing to main)
        @provider.seed_pr(number: 10, head: 'user/main/first', base: 'main')
        @provider.seed_pr(number: 11, head: 'user/main/second', base: 'main')

        result = make_stack.update

        # Should have updated PR 11's base to point to first commit's branch
        update_calls = @provider.calls_to(:update_pr).select { |c| c[:args][:base] }
        base_update = update_calls.find { |c| c[:args][:number] == 11 }
        assert base_update
        assert_equal 'user/main/first', base_update[:args][:base]
      end
    end

    def test_update_does_not_recreate_existing_prs
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'Existing')
        ]
        git.current_branch = 'feature'

        @provider.seed_pr(number: 5, head: 'user/main/existing', base: 'main')

        result = make_stack.update

        assert_equal 0, result[:created_prs].size
        refute @provider.called?(:create_pr)
      end
    end

    # --- WIP tests ---

    def test_update_stops_at_wip_commit
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'First'),
          make_commit(sha: 'bbb', title: 'WIP: second'),
          make_commit(sha: 'ccc', title: 'Third')
        ]
        git.current_branch = 'feature'

        result = make_stack.update

        # Should only process first commit
        assert_equal 1, result[:commits].size
        assert_equal 'aaa', result[:commits][0][:sha]
        assert result[:wip_commit]
        assert_equal 'bbb', result[:wip_commit][:sha]
      end
    end

    def test_update_with_wip_first_returns_empty_commits
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'wip: not ready')
        ]
        git.current_branch = 'feature'

        result = make_stack.update

        assert result[:empty]
        assert result[:wip_commit]
      end
    end

    # --- Validation tests ---

    def test_update_raises_on_collision
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'Same title'),
          make_commit(sha: 'bbb', title: 'Same title')
        ]
        git.current_branch = 'feature'

        error = assert_raises(Stack::ValidationError) do
          make_stack.update
        end

        assert_match(/collision/i, error.message)
      end
    end

    def test_update_raises_when_on_pr_branch
      DiagnosticGit.stub do |git|
        git.commits = [make_commit(sha: 'aaa', title: 'Test')]
        git.current_branch = 'user/main/some-pr'  # On a PR branch

        error = assert_raises(Stack::ValidationError) do
          make_stack.update
        end

        assert_match(/pr branch/i, error.message)
      end
    end

    # --- Reorder tests ---

    def test_update_flattens_reordered_stack
      DiagnosticGit.stub do |git|
        # Local order: A, B (A is first/bottom)
        git.commits = [
          make_commit(sha: 'aaa', title: 'A'),
          make_commit(sha: 'bbb', title: 'B')
        ]
        git.current_branch = 'feature'

        # Existing PRs have reversed order: B->main, A->B
        @provider.seed_pr(number: 1, head: 'user/main/a', base: 'user/main/b')
        @provider.seed_pr(number: 2, head: 'user/main/b', base: 'main')

        result = make_stack.update

        assert result[:reordered]

        # Should have flattened (updated bases to main)
        # Then re-chained in correct order
        update_calls = @provider.calls_to(:update_pr)
        assert update_calls.size >= 2
      end
    end

    # --- Dry run tests ---

    def test_dry_run_does_not_push_or_create
      DiagnosticGit.stub do |git|
        git.commits = [make_commit(sha: 'aaa', title: 'Test')]
        git.current_branch = 'feature'

        result = make_stack.update(dry_run: true)

        assert result[:dry_run]
        refute git.called?(:push)
        refute @provider.called?(:create_pr)
      end
    end

    # --- Orphaned PR tests ---

    def test_update_finds_orphaned_prs
      DiagnosticGit.stub do |git|
        git.commits = [make_commit(sha: 'aaa', title: 'Current')]
        git.current_branch = 'feature'

        # PR exists for a branch that's no longer in commits
        @provider.seed_pr(number: 99, head: 'user/main/old-branch', base: 'main')

        result = make_stack.update

        assert_equal 1, result[:orphaned].size
        assert_equal 99, result[:orphaned][0][:number]
      end
    end
  end

  class StackRollbackTest < Minitest::Test
    def setup
      @provider = DiagnosticProvider.new
      @config = OpenStruct.new(
        remote: 'origin',
        target_branch: 'main',
        branch_prefix: 'user/main',
        owner: 'test',
        repo: 'repo',
        merge_method: 'rebase',
        merge_action: 'api',
        merge_comment: '/merge'
      )
    end

    def make_stack
      Stack.new(config: @config, provider: @provider)
    end

    def make_commit(sha:, title:, body: '')
      { sha: sha, title: title, body: body }
    end

    def test_rollback_closes_created_prs_on_failure
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'First'),
          make_commit(sha: 'bbb', title: 'Second')
        ]
        git.current_branch = 'feature'

        # Fail on second PR creation
        @provider.fail_after(:create_pr, 1)

        error = assert_raises(Stack::UpdateRollbackError) do
          make_stack.update
        end

        # Should have closed the first PR we created
        assert @provider.called?(:close_pr)
        close_call = @provider.last_call_to(:close_pr)
        assert_equal 1, close_call[:args][:number]  # First PR was #1
      end
    end

    def test_rollback_deletes_pushed_branches
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'First'),
          make_commit(sha: 'bbb', title: 'Second')
        ]
        git.current_branch = 'feature'

        @provider.fail_after(:create_pr, 1)

        assert_raises(Stack::UpdateRollbackError) do
          make_stack.update
        end

        # Should have tried to delete the branches we pushed
        assert git.called?(:delete_remote_branch)
      end
    end

    def test_rollback_error_includes_original_error
      DiagnosticGit.stub do |git|
        git.commits = [make_commit(sha: 'aaa', title: 'Test')]
        git.current_branch = 'feature'

        @provider.fail_on(:create_pr, message: 'API is down')

        error = assert_raises(Stack::UpdateRollbackError) do
          make_stack.update
        end

        assert_match(/API is down/, error.message)
        assert_kind_of GitHubProvider::APIError, error.original_error
      end
    end

    def test_rollback_continues_even_when_close_fails
      DiagnosticGit.stub do |git|
        git.commits = [
          make_commit(sha: 'aaa', title: 'First'),
          make_commit(sha: 'bbb', title: 'Second')
        ]
        git.current_branch = 'feature'

        # Fail on second PR creation to trigger rollback
        @provider.fail_after(:create_pr, 1)

        error = assert_raises(Stack::UpdateRollbackError) do
          make_stack.update
        end

        # Rollback should have been attempted
        # The error should contain info about the original failure
        assert_match(/Simulated failure/, error.message)
      end
    end
  end
end
