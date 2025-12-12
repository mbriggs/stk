# frozen_string_literal: true

require 'yaml'
require 'open3'
require_relative 'git'

module Stk
  class Config
    class Error < StandardError; end

    DEFAULTS = {
      remote: 'origin',
      target_branch: nil,  # Will auto-detect
      merge_method: 'rebase',
      merge_action: 'api',
      merge_comment: '/merge'
    }.freeze

    VALID_MERGE_METHODS = %w[rebase squash merge].freeze
    VALID_MERGE_ACTIONS = %w[api comment].freeze

    # Allowed YAML types for safe loading
    PERMITTED_YAML_CLASSES = [Symbol].freeze

    attr_reader :username, :github_token, :owner, :repo,
                :remote, :target_branch, :merge_method,
                :merge_action, :merge_comment

    def self.load
      new
    end

    def initialize
      user_config = load_yaml(File.expand_path('~/.stkrc'))
      repo_config = load_yaml('.stk.yml')

      # Merge configs: defaults < user < repo
      config = DEFAULTS.merge(symbolize_keys(user_config)).merge(symbolize_keys(repo_config))

      @remote = config[:remote]
      @merge_method = config[:merge_method]
      @merge_action = config[:merge_action]
      @merge_comment = config[:merge_comment]

      # Validate remote before using it in shell commands
      validate_ref!(@remote, 'remote')

      # User config
      @username = config[:username] || detect_username
      @github_token = config[:github_token] || detect_token

      # Repo info (from git remote)
      @owner, @repo = detect_repo

      # Target branch - auto-detect if not specified
      @target_branch = config[:target_branch] || detect_target_branch

      # Validate
      validate!
    end

    def branch_prefix
      "#{username}/#{target_branch}"
    end

    private

    def validate_ref!(value, name)
      return if value.is_a?(String) && value =~ Git::VALID_REF_PATTERN && !value.include?('..') && !value.start_with?('-')

      raise Error, "Invalid #{name}: #{value.inspect}. " \
                   "Must match pattern: letters, numbers, dots, underscores, slashes, hyphens; " \
                   "must start with alphanumeric; cannot contain '..'"
    end

    def validate!
      errors = []

      unless VALID_MERGE_METHODS.include?(@merge_method)
        errors << "Invalid merge_method '#{@merge_method}'. Must be one of: #{VALID_MERGE_METHODS.join(', ')}"
      end

      unless VALID_MERGE_ACTIONS.include?(@merge_action)
        errors << "Invalid merge_action '#{@merge_action}'. Must be one of: #{VALID_MERGE_ACTIONS.join(', ')}"
      end

      if @username.nil? || @username.strip.empty?
        errors << "Username is required. Set 'username' in ~/.stkrc"
      elsif @username =~ /[^a-zA-Z0-9_-]/
        errors << "Username '#{@username}' contains invalid characters"
      end

      if @target_branch.nil? || @target_branch.strip.empty?
        errors << "Could not determine target branch. Set 'target_branch' in .stk.yml"
      elsif @target_branch !~ Git::VALID_REF_PATTERN
        errors << "Target branch '#{@target_branch}' contains invalid characters"
      end

      if @merge_action == 'comment' && (@merge_comment.nil? || @merge_comment.strip.empty?)
        errors << "merge_comment is required when merge_action is 'comment'"
      end

      unless errors.empty?
        raise Error, "Configuration errors:\n  #{errors.join("\n  ")}"
      end
    end

    def load_yaml(path)
      return {} unless File.exist?(path)
      # Use safe_load with permitted classes to prevent arbitrary code execution
      content = File.read(path)
      YAML.safe_load(content, permitted_classes: PERMITTED_YAML_CLASSES, aliases: true) || {}
    rescue Psych::DisallowedClass => e
      raise Error, "Security error in #{path}: #{e.message}\nConfig files should only contain simple data types."
    rescue Psych::SyntaxError, Errno::EACCES, Errno::EISDIR => e
      raise Error, "Failed to load #{path}: #{e.message}"
    end

    def symbolize_keys(hash)
      return {} unless hash.is_a?(Hash)
      hash.transform_keys(&:to_sym)
    rescue NoMethodError, TypeError
      # Return original hash if keys can't be converted to symbols
      hash
    end

    def detect_username
      # Try gh CLI (works with any auth storage backend)
      output, status = Open3.capture2('gh', 'api', 'user', '-q', '.login')
      return output.strip if status.success? && !output.strip.empty?

      # Fallback: try gh config file
      gh_config = File.expand_path('~/.config/gh/hosts.yml')
      if File.exist?(gh_config)
        content = File.read(gh_config)
        config = YAML.safe_load(content, permitted_classes: PERMITTED_YAML_CLASSES, aliases: true)
        user = config.dig('github.com', 'user')
        return user if user
      end

      # Fallback: try git config (safe - no user input in command)
      output, status = Open3.capture2('git', 'config', 'user.name')
      if status.success?
        git_user = output.strip
        return git_user.downcase.gsub(/[^a-z0-9_-]/, '') unless git_user.empty?
      end

      nil
    end

    def detect_token
      # 1. Environment variable
      return ENV['GITHUB_TOKEN'] if ENV['GITHUB_TOKEN']
      return ENV['GH_TOKEN'] if ENV['GH_TOKEN']

      # 2. gh CLI (works with any auth storage backend - keyring, file, etc.)
      output, status = Open3.capture2('gh', 'auth', 'token')
      return output.strip if status.success? && !output.strip.empty?

      # 3. gh CLI config file (fallback for older gh versions)
      gh_config = File.expand_path('~/.config/gh/hosts.yml')
      if File.exist?(gh_config)
        content = File.read(gh_config)
        config = YAML.safe_load(content, permitted_classes: PERMITTED_YAML_CLASSES, aliases: true)
        token = config.dig('github.com', 'oauth_token')
        return token if token
      end

      raise Error, "No GitHub token found.\n\n" \
                   "Set one of:\n" \
                   "  export GITHUB_TOKEN=ghp_xxx\n" \
                   "  export GH_TOKEN=ghp_xxx\n" \
                   "  echo 'github_token: ghp_xxx' >> ~/.stkrc\n\n" \
                   "Or install gh CLI: brew install gh && gh auth login"
    end

    def detect_repo
      # @remote has already been validated at this point
      output, status = Open3.capture2('git', 'remote', 'get-url', @remote)
      url = output.strip

      if !status.success? || url.empty?
        raise Error, "No git remote '#{@remote}' found. Are you in a git repository?"
      end

      # Handle SSH: git@github.com:owner/repo.git
      if url =~ %r{git@github\.com:([^/]+)/(.+?)(?:\.git)?$}
        return [Regexp.last_match(1), Regexp.last_match(2)]
      end

      # Handle HTTPS: https://github.com/owner/repo.git
      if url =~ %r{https://github\.com/([^/]+)/(.+?)(?:\.git)?$}
        return [Regexp.last_match(1), Regexp.last_match(2)]
      end

      raise Error, "Could not parse owner/repo from remote URL: #{url}\n" \
                   "Expected GitHub SSH or HTTPS URL"
    end

    def detect_target_branch
      # @remote has already been validated at this point
      output, status = Open3.capture2('git', 'symbolic-ref', "refs/remotes/#{@remote}/HEAD")
      if status.success? && !output.strip.empty?
        return output.strip.sub(%r{^refs/remotes/#{Regexp.escape(@remote)}/}, '')
      end

      # Fallback: try common defaults
      %w[main master].each do |branch|
        _, status = Open3.capture2('git', 'show-ref', '--verify', '--quiet', "refs/remotes/#{@remote}/#{branch}")
        return branch if status.success?
      end

      nil
    end
  end
end
