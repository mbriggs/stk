# frozen_string_literal: true

require 'open3'
require_relative 'log'

module Stk
  module Git
    class Error < StandardError; end

    # Pattern for valid git ref names (branch, remote, etc.)
    # Disallows shell metacharacters and git-forbidden sequences
    VALID_REF_PATTERN = /\A[a-zA-Z0-9][a-zA-Z0-9._\/-]*\z/

    class << self
      def fetch(remote)
        validate_ref!(remote, 'remote')
        run('git', 'fetch', remote)
      end

      def log(range, reverse: false)
        # Validate range components (e.g., "origin/main..HEAD")
        range.split('..').each { |part| validate_ref!(part, 'ref') }

        # Use NULL byte as separator to handle multi-line commit bodies
        # Format: SHA<NUL>subject<NUL>body<NUL> for each commit
        format = '%H%x00%s%x00%b%x00'
        args = ['git', 'log', range, "--format=#{format}"]
        args << '--reverse' if reverse

        output = run(*args)
        return [] if output.strip.empty?

        # Parse entries - each commit is 3 fields separated by NULL
        parts = output.split("\x00")
        commits = []

        parts.each_slice(3) do |sha, title, body|
          next if sha.nil? || sha.strip.empty?
          commits << {
            sha: sha.strip,
            title: title&.strip || '',
            body: body&.strip || ''
          }
        end

        commits
      end

      def push(remote, refs, force: false, atomic: false)
        validate_ref!(remote, 'remote')
        refs = [refs] unless refs.is_a?(Array)
        refs.each { |ref| validate_refspec!(ref) }

        args = ['git', 'push']
        args << '--force' if force
        args << '--atomic' if atomic
        args << remote
        args.concat(refs)
        run(*args)
      end

      def delete_remote_branch(remote, branch)
        validate_ref!(remote, 'remote')
        validate_ref!(branch, 'branch')
        run('git', 'push', remote, ":#{branch}")
      end

      def rebase(onto)
        validate_ref!(onto, 'ref')
        run('git', 'rebase', onto)
      end

      def rev_parse(ref)
        validate_ref!(ref, 'ref')
        run('git', 'rev-parse', ref).strip
      end

      def remote_url(remote)
        validate_ref!(remote, 'remote')
        run('git', 'remote', 'get-url', remote).strip
      end

      def current_branch
        run('git', 'branch', '--show-current').strip
      end

      def default_branch(remote)
        validate_ref!(remote, 'remote')

        # Try to get the default branch from remote HEAD
        output, status = Open3.capture2('git', 'symbolic-ref', "refs/remotes/#{remote}/HEAD")
        if status.success? && !output.strip.empty?
          # refs/remotes/origin/HEAD -> main
          output.strip.sub(%r{^refs/remotes/#{Regexp.escape(remote)}/}, '')
        else
          # Fallback: try common defaults
          %w[main master].find do |branch|
            _, status = Open3.capture2('git', 'show-ref', '--verify', '--quiet', "refs/remotes/#{remote}/#{branch}")
            status.success?
          end || 'main'
        end
      end

      def in_repo?
        _, status = Open3.capture2('git', 'rev-parse', '--git-dir')
        status.success?
      end

      def branch_exists?(remote, branch)
        validate_ref!(remote, 'remote')
        validate_ref!(branch, 'branch')
        _, status = Open3.capture2('git', 'show-ref', '--verify', '--quiet', "refs/remotes/#{remote}/#{branch}")
        status.success?
      end

      def dirty?
        # Check for uncommitted changes (staged or unstaged)
        output, = Open3.capture2('git', 'status', '--porcelain')
        !output.strip.empty?
      end

      def stash
        # Include untracked files (-u) so we stash everything dirty? detected
        run('git', 'stash', 'push', '-u', '-m', 'stk: auto-stash')

        # Verify stash was actually created (git stash exits 0 even with nothing to stash)
        output, status = Open3.capture2('git', 'stash', 'list', '-1')
        unless status.success? && output.include?('stk: auto-stash')
          raise Error, "Stash was not created. Expected 'stk: auto-stash' in stash list, got: #{output.strip}"
        end

        'stash@{0}'
      end

      def stash_pop(expected_message: nil)
        # Verify we're popping the right stash if expected_message provided
        if expected_message
          output, status = Open3.capture2('git', 'stash', 'list', '-1')
          if status.success? && !output.include?(expected_message)
            raise Error, "Stash entry mismatch: expected '#{expected_message}' but found '#{output.strip}'. " \
                         "Someone may have modified the stash. Run 'git stash list' to inspect."
          end
        end
        run('git', 'stash', 'pop')
      end

      def stash_list
        output, = Open3.capture2('git', 'stash', 'list')
        output
      end

      private

      def validate_ref!(value, name)
        return if value =~ VALID_REF_PATTERN && !value.include?('..') && !value.start_with?('-')

        raise Error, "Invalid #{name}: #{value.inspect}. " \
                     "Must match pattern: letters, numbers, dots, underscores, slashes, hyphens; " \
                     "must start with alphanumeric; cannot contain '..'"
      end

      def validate_refspec!(refspec)
        # Refspecs can be: sha:refs/heads/branch, :branch (delete), or simple ref
        parts = refspec.split(':', 2)  # Split into at most 2 parts
        parts.each do |part|
          next if part.empty? # Empty is valid (e.g., ":branch" for delete)
          next if part =~ /\A[a-f0-9]{40}\z/ # Full SHA

          # For refs/ paths, validate the remainder AND check for path traversal
          if part.start_with?('refs/')
            remainder = part[5..]  # Everything after 'refs/'
            if remainder =~ VALID_REF_PATTERN && !part.include?('..')
              next
            else
              raise Error, "Invalid refspec: #{part.inspect}. Path traversal or invalid characters detected."
            end
          end

          validate_ref!(part, 'refspec component')
        end
      end

      def run(*args)
        Log.debug_git(args[1], *args[2..])
        output, status = Open3.capture2e(*args)
        unless status.success?
          raise Error, "Git command failed: #{args.join(' ')}\n#{output}"
        end
        output
      end
    end
  end
end
