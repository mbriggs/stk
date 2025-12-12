# frozen_string_literal: true

module Stk
  # A test double for the Git module that records calls and returns canned responses.
  # Use this to test Stack logic without running actual git commands.
  #
  # Example:
  #   DiagnosticGit.stub do |git|
  #     git.commits = [{ sha: 'abc123', title: 'Test', body: '' }]
  #     git.current_branch = 'feature'
  #
  #     # Run test...
  #
  #     assert git.called?(:push)
  #   end
  #
  module DiagnosticGit
    class << self
      attr_accessor :commits, :current_branch, :dirty, :default_branch_name
      attr_reader :calls

      def reset!
        @calls = []
        @commits = []
        @current_branch = 'feature'
        @dirty = false
        @default_branch_name = 'main'
        @failure_config = nil
        @deleted_branches = []
      end

      # Stub the real Git module with this diagnostic version for the duration of a block
      def stub
        reset!
        original_methods = {}

        # Store original methods and replace with diagnostic versions
        methods_to_stub.each do |method|
          original_methods[method] = Git.method(method)
          diagnostic = self
          Git.define_singleton_method(method) do |*args, **kwargs, &block|
            diagnostic.send(method, *args, **kwargs, &block)
          end
        end

        yield self
      ensure
        # Restore original methods
        original_methods.each do |method, original|
          Git.define_singleton_method(method, original)
        end
      end

      # --- Git methods ---

      def fetch(remote)
        record_call(:fetch, remote: remote)
        maybe_fail!(:fetch)
      end

      def log(range, reverse: false)
        record_call(:log, range: range, reverse: reverse)
        maybe_fail!(:log)
        reverse ? @commits : @commits.reverse
      end

      def push(remote, refs, force: false, atomic: false)
        record_call(:push, remote: remote, refs: refs, force: force, atomic: atomic)
        maybe_fail!(:push)
      end

      def delete_remote_branch(remote, branch)
        record_call(:delete_remote_branch, remote: remote, branch: branch)
        maybe_fail!(:delete_remote_branch)
        @deleted_branches << branch
      end

      def rebase(onto)
        record_call(:rebase, onto: onto)
        maybe_fail!(:rebase)
      end

      def rev_parse(ref)
        record_call(:rev_parse, ref: ref)
        maybe_fail!(:rev_parse)
        # Return a fake SHA based on ref
        Digest::SHA1.hexdigest(ref)[0..39]
      end

      def remote_url(remote)
        record_call(:remote_url, remote: remote)
        maybe_fail!(:remote_url)
        "git@github.com:owner/repo.git"
      end

      def current_branch
        record_call(:current_branch)
        maybe_fail!(:current_branch)
        @current_branch
      end

      def default_branch(remote)
        record_call(:default_branch, remote: remote)
        maybe_fail!(:default_branch)
        @default_branch_name
      end

      def in_repo?
        record_call(:in_repo?)
        true
      end

      def branch_exists?(remote, branch)
        record_call(:branch_exists?, remote: remote, branch: branch)
        maybe_fail!(:branch_exists?)
        false
      end

      def dirty?
        record_call(:dirty?)
        @dirty
      end

      def stash
        record_call(:stash)
        maybe_fail!(:stash)
        'stash@{0}'
      end

      def stash_pop(expected_message: nil)
        record_call(:stash_pop, expected_message: expected_message)
        maybe_fail!(:stash_pop)
      end

      def stash_list
        record_call(:stash_list)
        ''
      end

      # --- Test setup helpers ---

      def fail_on(method, message: 'Simulated git failure')
        @failure_config = { method: method, error: Git::Error.new(message) }
      end

      def clear_failure
        @failure_config = nil
      end

      # --- Test assertion helpers ---

      def called?(method)
        @calls.any? { |c| c[:method] == method }
      end

      def call_count(method)
        @calls.count { |c| c[:method] == method }
      end

      def calls_to(method)
        @calls.select { |c| c[:method] == method }
      end

      def last_call_to(method)
        @calls.reverse.find { |c| c[:method] == method }
      end

      def deleted_branches
        @deleted_branches
      end

      private

      def methods_to_stub
        %i[
          fetch log push delete_remote_branch rebase rev_parse remote_url
          current_branch default_branch in_repo? branch_exists? dirty?
          stash stash_pop stash_list
        ]
      end

      def record_call(method, **args)
        @calls ||= []
        @calls << { method: method, args: args }
      end

      def maybe_fail!(method)
        return unless @failure_config
        return unless @failure_config[:method] == method

        error = @failure_config[:error]
        @failure_config = nil
        raise error
      end
    end
  end
end

# Ensure calls array is initialized
Stk::DiagnosticGit.instance_variable_set(:@calls, [])
