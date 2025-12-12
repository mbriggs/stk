# frozen_string_literal: true

require_relative 'test_helper'

module Stk
  class SlugifyTest < Minitest::Test
    def setup
      config = OpenStruct.new(
        remote: 'origin',
        target_branch: 'main',
        branch_prefix: 'user/main',
        owner: 'test',
        repo: 'repo'
      )
      @stack = Stack.new(config: config, provider: DiagnosticProvider.new)
    end

    def slugify(title)
      @stack.send(:slugify, title)
    end

    def test_normal_title
      assert_equal 'add-user-authentication', slugify('Add user authentication')
    end

    def test_preserves_numbers
      assert_equal 'fix-issue-123', slugify('Fix issue 123')
    end

    def test_collapses_multiple_spaces
      assert_equal 'fix-the-bug', slugify('Fix   the   bug')
    end

    def test_removes_special_characters
      assert_equal 'fix-bug-in-auth', slugify('Fix bug in auth!')
      assert_equal 'whats-new', slugify("What's new?")
      assert_equal 'update-readmemd', slugify('Update README.md')  # dots removed, text concatenated
    end

    def test_handles_unicode
      assert_equal 'cafe-resume', slugify('Café résumé')
      assert_equal 'add-emoji', slugify('Add 🚀 emoji')
    end

    def test_truncates_long_titles
      long_title = 'a' * 100
      result = slugify(long_title)
      assert result.length <= 50
    end

    def test_handles_empty_title
      result = slugify('')
      assert result.start_with?('untitled-')
    end

    def test_handles_nil_title
      result = slugify(nil)
      assert result.start_with?('untitled-')
    end

    def test_handles_only_special_characters
      result = slugify('!@#$%^&*()')
      assert result.start_with?('untitled-')
    end

    def test_trims_leading_trailing_dashes
      assert_equal 'test', slugify('--test--')
      assert_equal 'test', slugify('  test  ')
    end

    def test_lowercase
      assert_equal 'my-feature', slugify('MY FEATURE')
    end
  end

  class WipCommitTest < Minitest::Test
    def setup
      config = OpenStruct.new(
        remote: 'origin',
        target_branch: 'main',
        branch_prefix: 'user/main',
        owner: 'test',
        repo: 'repo'
      )
      @stack = Stack.new(config: config, provider: DiagnosticProvider.new)
    end

    def wip?(title)
      @stack.send(:wip_commit?, title)
    end

    def test_wip_alone
      assert wip?('wip')
      assert wip?('WIP')
      assert wip?('Wip')
    end

    def test_wip_with_colon
      assert wip?('WIP: working on feature')
      assert wip?('wip: stuff')
    end

    def test_wip_with_space
      assert wip?('WIP working on feature')
      assert wip?('wip stuff')
    end

    def test_wip_at_end_not_matched
      refute wip?('This is not WIP')
    end

    def test_wip_in_middle_not_matched
      refute wip?('Not a WIP commit')
    end

    def test_wipe_not_matched
      refute wip?('Wipe the database')
      refute wip?('wipe old data')
    end

    def test_wippy_not_matched
      refute wip?('Wippy the feature')
    end

    def test_nil_title
      refute wip?(nil)
    end

    def test_empty_title
      refute wip?('')
    end

    def test_whitespace_handling
      assert wip?('  wip  ')
      assert wip?('  WIP: test  ')
    end
  end

  class CommitsReorderedTest < Minitest::Test
    def setup
      config = OpenStruct.new(
        remote: 'origin',
        target_branch: 'main',
        branch_prefix: 'user/main',
        owner: 'test',
        repo: 'repo'
      )
      @stack = Stack.new(config: config, provider: DiagnosticProvider.new)
    end

    def reordered?(commits, pr_by_branch)
      @stack.send(:commits_reordered?, commits, pr_by_branch)
    end

    def test_empty_commits_not_reordered
      refute reordered?([], {})
    end

    def test_single_commit_not_reordered
      commits = [{ branch: 'user/main/a' }]
      pr_by_branch = { 'user/main/a' => { base: 'main', head: 'user/main/a' } }
      refute reordered?(commits, pr_by_branch)
    end

    def test_correctly_ordered_not_reordered
      commits = [
        { branch: 'user/main/a' },
        { branch: 'user/main/b' }
      ]
      pr_by_branch = {
        'user/main/a' => { base: 'main', head: 'user/main/a' },
        'user/main/b' => { base: 'user/main/a', head: 'user/main/b' }
      }
      refute reordered?(commits, pr_by_branch)
    end

    def test_reversed_order_is_reordered
      commits = [
        { branch: 'user/main/a' },
        { branch: 'user/main/b' }
      ]
      # PRs exist but B points to main instead of A
      pr_by_branch = {
        'user/main/a' => { base: 'user/main/b', head: 'user/main/a' },
        'user/main/b' => { base: 'main', head: 'user/main/b' }
      }
      assert reordered?(commits, pr_by_branch)
    end

    def test_new_commits_without_prs_not_reordered
      commits = [
        { branch: 'user/main/a' },
        { branch: 'user/main/b' }
      ]
      # No PRs exist yet
      pr_by_branch = {}
      refute reordered?(commits, pr_by_branch)
    end

    def test_partial_prs_checks_only_existing
      commits = [
        { branch: 'user/main/a' },
        { branch: 'user/main/b' },
        { branch: 'user/main/c' }
      ]
      # Only first PR exists, correctly based on main
      pr_by_branch = {
        'user/main/a' => { base: 'main', head: 'user/main/a' }
      }
      refute reordered?(commits, pr_by_branch)
    end
  end
end
