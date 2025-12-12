# frozen_string_literal: true

require_relative '../stk'

module Stk
  class CLI
    VERSION = '0.1.0'

    COMMANDS = {
      'update' => 'Push commits and create/update PRs',
      'status' => 'Show stack status',
      'merge'  => 'Merge a PR (usage: stk merge <pr-number>)',
      'rename' => 'Rename a branch (usage: stk rename <old> <new>)',
      'help'   => 'Show this help message'
    }.freeze

    def self.run(args)
      new.run(args)
    end

    def run(args)
      command = args.shift || 'status'

      # Check we're in a git repo for commands that need it
      unless %w[help --help -h version --version -v].include?(command) || Git.in_repo?
        abort "Not in a git repository"
      end

      case command
      when 'update', 'up'
        dry_run = args.delete('--dry-run') || args.delete('-n')
        force = args.delete('--force') || args.delete('-f')
        Stk.update(dry_run: !!dry_run, force: !!force)

      when 'status', 'st'
        Stk.status

      when 'merge'
        wait = args.delete('--wait') || args.delete('-w')
        pr_arg = args.shift
        abort "Usage: stk merge <pr-number> [--wait]" unless pr_arg
        begin
          pr_number = Integer(pr_arg)
          abort "PR number must be positive" unless pr_number.positive?
        rescue ArgumentError
          abort "Invalid PR number: #{pr_arg.inspect}. Must be a positive integer."
        end
        Stk.merge(pr_number, wait: !!wait)

      when 'rename', 'mv'
        old_branch, new_branch = args.shift(2)
        abort "Usage: stk rename <old-branch> <new-branch>" unless old_branch && new_branch
        Stk.rename(old_branch, new_branch)

      when 'help', '--help', '-h'
        print_help

      when 'version', '--version', '-v'
        puts "stk #{VERSION}"

      else
        abort "Unknown command: #{command}\nRun 'stk help' for usage."
      end
    rescue Config::Error => e
      abort "Config error: #{e.message}"
    rescue Git::Error => e
      abort "Git error: #{e.message}"
    rescue GitHubProvider::APIError => e
      abort "GitHub API error: #{e.message}"
    rescue Interrupt
      puts "\nAborted."
      exit 1
    end

    private

    def print_help
      puts <<~HELP
        stk - Stacked Pull Requests

        Usage: stk <command> [options]

        Commands:
          update, up     Push commits and create/update PRs
          status, st     Show stack status
          merge <n>      Merge PR #n
          rename <a> <b> Rename branch a to b
          help           Show this help message
          version        Show version

        Options:
          update:
            --dry-run, -n    Show what would be done without doing it
            --force, -f      Auto-close orphaned PRs without prompting

          merge:
            --wait, -w       Wait for merge to complete (for merge_action: comment)

        Configuration:
          ~/.stkrc           User config (username, github_token)
          .stk.yml           Repo config (target_branch, merge_method, etc.)

        Environment:
          GITHUB_TOKEN       GitHub API token (or GH_TOKEN)

        Config options:
          username           Your GitHub username
          github_token       GitHub API token
          target_branch      Base branch for PRs (default: auto-detect)
          remote             Git remote name (default: origin)
          merge_method       How to merge: rebase, squash, merge (default: rebase)
          merge_action       How to merge: api, comment (default: api)
          merge_comment      Comment to post when merge_action is comment (default: /merge)

        Branch naming:
          Branches are named: <username>/<target>/<slugified-title>
          Example: mbriggs/main/add-user-authentication
      HELP
    end
  end
end
