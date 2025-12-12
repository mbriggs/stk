# frozen_string_literal: true

module Stk
  # A test double for GitHubProvider that records calls and maintains state.
  # Use this to test Stack logic without hitting the GitHub API.
  #
  # Example:
  #   provider = DiagnosticProvider.new
  #   provider.seed_pr(number: 1, head: 'user/main/foo', base: 'main', state: 'open')
  #   stack = Stack.new(config: config, provider: provider)
  #   result = stack.update
  #   assert provider.called?(:create_pr)
  #
  class DiagnosticProvider
    attr_reader :calls

    def initialize
      @calls = []
      @prs = {}
      @next_pr_number = 1
      @check_status = :passing
      @approved = false
      @mergeable = true
      @failure_config = nil
    end

    # --- GitHub API methods ---

    def list_prs(state: 'open')
      record_call(:list_prs, state: state)
      maybe_fail!(:list_prs)
      @prs.values.select { |pr| pr[:state] == state }
    end

    def get_pr(number)
      record_call(:get_pr, number: number)
      maybe_fail!(:get_pr)
      pr = @prs[number]
      raise GitHubProvider::APIError.new("PR ##{number} not found", status: 404) unless pr
      pr
    end

    def create_pr(base:, head:, title:, body:)
      record_call(:create_pr, base: base, head: head, title: title, body: body)
      maybe_fail!(:create_pr)

      pr = {
        number: @next_pr_number,
        title: title,
        body: body,
        state: 'open',
        head: head,
        base: base,
        merged: false,
        mergeable: true
      }
      @prs[@next_pr_number] = pr
      @next_pr_number += 1
      pr
    end

    def update_pr(number, base: nil, title: nil, body: nil)
      record_call(:update_pr, number: number, base: base, title: title, body: body)
      maybe_fail!(:update_pr)

      pr = @prs[number]
      raise GitHubProvider::APIError.new("PR ##{number} not found", status: 404) unless pr

      pr[:base] = base if base
      pr[:title] = title if title
      pr[:body] = body if body
      pr
    end

    def close_pr(number)
      record_call(:close_pr, number: number)
      maybe_fail!(:close_pr)

      pr = @prs[number]
      raise GitHubProvider::APIError.new("PR ##{number} not found", status: 404) unless pr
      pr[:state] = 'closed'
    end

    def merge_pr(number, method: 'rebase')
      record_call(:merge_pr, number: number, method: method)
      maybe_fail!(:merge_pr)

      pr = @prs[number]
      raise GitHubProvider::APIError.new("PR ##{number} not found", status: 404) unless pr
      pr[:state] = 'closed'
      pr[:merged] = true
    end

    def comment_pr(number, body)
      record_call(:comment_pr, number: number, body: body)
      maybe_fail!(:comment_pr)
    end

    def pr_status(number)
      record_call(:pr_status, number: number)
      maybe_fail!(:pr_status)

      {
        checks: @check_status,
        approved: @approved,
        mergeable: @mergeable,
        mergeable_state: @mergeable ? 'clean' : 'blocked'
      }
    end

    # --- Test setup helpers ---

    # Seed a PR into the provider's state
    def seed_pr(number: nil, head:, base:, title: 'Test PR', body: '', state: 'open', merged: false)
      num = number || @next_pr_number
      @next_pr_number = num + 1 if num >= @next_pr_number

      @prs[num] = {
        number: num,
        title: title,
        body: body,
        state: state,
        head: head,
        base: base,
        merged: merged,
        mergeable: true
      }
      @prs[num]
    end

    # Configure pr_status responses
    def set_pr_status(checks: :passing, approved: false, mergeable: true)
      @check_status = checks
      @approved = approved
      @mergeable = mergeable
    end

    # Configure a method to fail on next call
    def fail_on(method, error_class: GitHubProvider::APIError, message: 'Simulated failure', status: 500)
      @failure_config = {
        method: method,
        error: error_class.new(message, status: status)
      }
    end

    # Configure a method to fail after N successful calls
    def fail_after(method, count, error_class: GitHubProvider::APIError, message: 'Simulated failure', status: 500)
      @failure_config = {
        method: method,
        after: count,
        current: 0,
        error: error_class.new(message, status: status)
      }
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

    def reset!
      @calls = []
      @prs = {}
      @next_pr_number = 1
      @failure_config = nil
    end

    # Get current PR state (for assertions)
    def pr(number)
      @prs[number]
    end

    def all_prs
      @prs.values
    end

    private

    def record_call(method, **args)
      @calls << { method: method, args: args }
    end

    def maybe_fail!(method)
      return unless @failure_config
      return unless @failure_config[:method] == method

      if @failure_config[:after]
        @failure_config[:current] += 1
        return if @failure_config[:current] <= @failure_config[:after]
      end

      error = @failure_config[:error]
      @failure_config = nil unless @failure_config[:after] # One-shot unless counting
      raise error
    end
  end
end
