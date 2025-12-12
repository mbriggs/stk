# frozen_string_literal: true

module Stk
  module Log
    extend self

    def debug?
      ENV['STK_DEBUG'] == '1' || ENV['STK_DEBUG'] == 'true'
    end

    def debug(message)
      return unless debug?
      warn "\e[90m[stk] #{message}\e[0m"
    end

    def debug_git(command, *args)
      return unless debug?
      debug "git #{command} #{args.join(' ')}"
    end

    def debug_api(method, path, status = nil)
      return unless debug?
      msg = "#{method} #{path}"
      msg += " -> #{status}" if status
      debug msg
    end
  end
end
