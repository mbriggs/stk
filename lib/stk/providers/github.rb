# frozen_string_literal: true

require 'net/http'
require 'json'
require 'uri'
require_relative '../log'

module Stk
  class GitHubProvider
    class APIError < StandardError
      attr_reader :status, :response

      def initialize(message, status: nil, response: nil)
        super(message)
        @status = status
        @response = response
      end
    end

    class ParseError < APIError; end

    BASE_URL = 'https://api.github.com'
    MAX_RETRIES = 3
    RETRY_DELAY = 2  # seconds
    PER_PAGE = 100
    MAX_PAGES = 50  # Safety limit: 50 * 100 = 5000 PRs max

    # GitHub limits
    MAX_TITLE_LENGTH = 256
    MAX_BODY_LENGTH = 65_536

    def initialize(owner:, repo:, token:)
      @owner = owner
      @repo = repo
      @token = token
    end

    def list_prs(state: 'open')
      # Paginate through all PRs
      all_prs = []
      page = 1

      loop do
        path = "/repos/#{enc(@owner)}/#{enc(@repo)}/pulls?" \
               "state=#{enc(state)}&per_page=#{PER_PAGE}&page=#{page}"
        prs = get(path)

        # Validate response is an array
        unless prs.is_a?(Array)
          raise ParseError.new("Expected array of PRs, got #{prs.class}")
        end

        break if prs.empty?

        all_prs.concat(prs.map { |pr| normalize_pr(pr) })

        # GitHub returns fewer than per_page when on last page
        break if prs.size < PER_PAGE

        page += 1

        # Safety limit to prevent infinite loops
        break if page > MAX_PAGES
      end

      all_prs
    end

    def get_pr(number)
      num = validate_pr_number(number)
      pr = get("/repos/#{enc(@owner)}/#{enc(@repo)}/pulls/#{num}")
      normalize_pr(pr)
    end

    def create_pr(base:, head:, title:, body:)
      validate_pr_content(title: title, body: body)

      resp = post("/repos/#{enc(@owner)}/#{enc(@repo)}/pulls", {
        base: base,
        head: head,
        title: title,
        body: body || ''
      })
      normalize_pr(resp)
    end

    def update_pr(number, base: nil, title: nil, body: nil)
      num = validate_pr_number(number)
      validate_pr_content(title: title, body: body)

      payload = { base: base, title: title, body: body }.compact
      return if payload.empty?
      resp = patch("/repos/#{enc(@owner)}/#{enc(@repo)}/pulls/#{num}", payload)
      normalize_pr(resp)
    end

    def close_pr(number)
      num = validate_pr_number(number)
      patch("/repos/#{enc(@owner)}/#{enc(@repo)}/pulls/#{num}", { state: 'closed' })
    end

    def merge_pr(number, method: 'rebase')
      num = validate_pr_number(number)
      put("/repos/#{enc(@owner)}/#{enc(@repo)}/pulls/#{num}/merge", {
        merge_method: method
      })
    end

    def comment_pr(number, body)
      num = validate_pr_number(number)
      post("/repos/#{enc(@owner)}/#{enc(@repo)}/issues/#{num}/comments", { body: body })
    end

    def pr_status(number)
      num = validate_pr_number(number)

      # Get PR details (includes mergeable state)
      pr = get("/repos/#{enc(@owner)}/#{enc(@repo)}/pulls/#{num}")

      # Get check runs for the head SHA (uses different Accept header)
      head_sha = pr.dig('head', 'sha')
      raise ParseError.new("PR response missing head.sha") unless head_sha

      checks = get("/repos/#{enc(@owner)}/#{enc(@repo)}/commits/#{enc(head_sha)}/check-runs",
                   accept: 'application/vnd.github+json')

      # Validate checks response
      unless checks.is_a?(Hash)
        raise ParseError.new("Expected Hash for check-runs response, got #{checks.class}")
      end

      # Get reviews
      reviews = get("/repos/#{enc(@owner)}/#{enc(@repo)}/pulls/#{num}/reviews")

      # Determine check status
      check_runs = checks['check_runs'] || []
      check_status = if check_runs.empty?
        :none
      elsif check_runs.all? { |c| c['conclusion'] == 'success' }
        :passing
      elsif check_runs.any? { |c| c['status'] == 'in_progress' || c['status'] == 'queued' }
        :pending
      else
        :failing
      end

      # Determine approval status (only count most recent review per user)
      # Filter out reviews with deleted users (user can be null)
      reviews = [] unless reviews.is_a?(Array)
      valid_reviews = reviews.select { |r| r.is_a?(Hash) && r['user'].is_a?(Hash) }
      reviews_by_user = valid_reviews.group_by { |r| r['user']['login'] }
      latest_reviews = reviews_by_user.transform_values { |rs| rs.max_by { |r| r['submitted_at'] } }
      approved = latest_reviews.values.any? { |r| r['state'] == 'APPROVED' }

      # Determine mergeable status
      mergeable = case pr['mergeable_state']
      when 'clean', 'has_hooks', 'unstable' then true
      when 'dirty' then :conflict
      when 'blocked' then :blocked
      else false
      end

      {
        checks: check_status,
        approved: approved,
        mergeable: mergeable,
        mergeable_state: pr['mergeable_state']
      }
    end

    private

    # Validate PR number is a positive integer
    def validate_pr_number(number)
      num = Integer(number)
      raise APIError.new("Invalid PR number: must be positive, got #{num}") unless num.positive?
      num
    rescue ArgumentError, TypeError
      raise APIError.new("Invalid PR number: #{number.inspect}. Must be a positive integer.")
    end

    # Validate PR title and body lengths
    def validate_pr_content(title: nil, body: nil)
      if title && title.to_s.length > MAX_TITLE_LENGTH
        raise APIError.new("PR title too long (#{title.length} chars, max #{MAX_TITLE_LENGTH}): #{title[0..50]}...")
      end
      if body && body.to_s.length > MAX_BODY_LENGTH
        raise APIError.new("PR body too long (#{body.length} chars, max #{MAX_BODY_LENGTH})")
      end
    end

    # URL-encode a path component
    def enc(value)
      URI.encode_www_form_component(value.to_s)
    end

    def normalize_pr(pr)
      raise ParseError.new("Invalid PR response: expected Hash, got #{pr.class}") unless pr.is_a?(Hash)

      head_ref = pr.dig('head', 'ref')
      base_ref = pr.dig('base', 'ref')
      raise ParseError.new("PR response missing head.ref or base.ref") unless head_ref && base_ref

      number = pr['number']
      raise ParseError.new("PR response missing 'number'") unless number.is_a?(Integer)

      state = pr['state']
      raise ParseError.new("PR response missing 'state'") unless state.is_a?(String)

      {
        number: number,
        title: pr['title'].to_s,
        body: pr['body'].to_s,
        state: state,
        head: head_ref,
        base: base_ref,
        mergeable: pr['mergeable'],
        merged: pr['merged']
      }
    end

    def get(path, accept: nil)
      request(Net::HTTP::Get, path, nil, accept: accept)
    end

    def post(path, body)
      request(Net::HTTP::Post, path, body)
    end

    def patch(path, body)
      request(Net::HTTP::Patch, path, body)
    end

    def put(path, body)
      request(Net::HTTP::Put, path, body)
    end

    def request(method_class, path, body = nil, accept: nil)
      retries = 0
      method_name = method_class.name.split('::').last.upcase

      begin
        uri = URI("#{BASE_URL}#{path}")
        Log.debug_api(method_name, path)

        # Use Net::HTTP.start block to ensure connection is properly closed
        Net::HTTP.start(uri.host, uri.port,
                        use_ssl: true,
                        open_timeout: 10,
                        read_timeout: 30) do |http|
          req = method_class.new(uri)
          req['Authorization'] = "Bearer #{@token}"
          req['Accept'] = accept || 'application/vnd.github+json'
          req['X-GitHub-Api-Version'] = '2022-11-28'
          req['Content-Type'] = 'application/json' if body

          req.body = body.to_json if body

          res = http.request(req)
          Log.debug_api(method_name, path, res.code)

          return handle_response(res, path)
        end
      rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNRESET, Errno::ECONNREFUSED => e
        retries += 1
        if retries <= MAX_RETRIES
          warn "Network error (#{e.class}), retrying in #{RETRY_DELAY}s... (#{retries}/#{MAX_RETRIES})"
          sleep RETRY_DELAY
          retry
        end
        raise APIError.new("Network error after #{MAX_RETRIES} retries: #{e.message}")
      end
    end

    def handle_response(res, path)
      case res
      when Net::HTTPSuccess
        parse_json(res.body, path)

      when Net::HTTPTooManyRequests
        # Rate limited - check for Retry-After header
        retry_after = res['Retry-After']&.to_i || 60
        raise APIError.new(
          "Rate limit exceeded. Retry after #{retry_after} seconds.\n" \
          "Check your rate limit at: https://api.github.com/rate_limit",
          status: 429, response: res
        )

      when Net::HTTPUnauthorized
        raise APIError.new(
          "Authentication failed. Check your token.\n" \
          "Token should have 'repo' scope for private repos.",
          status: 401, response: res
        )

      when Net::HTTPForbidden
        error = parse_json(res.body, path) rescue {}
        message = if error['message']&.include?('rate limit')
          "Rate limit exceeded.\n#{error['message']}"
        else
          "Forbidden: #{error['message'] || 'Unknown error'}"
        end
        raise APIError.new(message, status: 403, response: res)

      when Net::HTTPNotFound
        raise APIError.new(
          "Not found: #{path}\nCheck that the repository exists and you have access.",
          status: 404, response: res
        )

      when Net::HTTPUnprocessableEntity
        error = parse_json(res.body, path) rescue { 'message' => 'Unknown error' }
        error_details = error['errors']&.map { |e| e['message'] }&.compact&.join(', ')
        message = error['message'] || 'Validation failed'
        message += ": #{error_details}" if error_details && !error_details.empty?
        raise APIError.new("Validation error: #{message}", status: 422, response: res)

      when Net::HTTPServerError
        raise APIError.new(
          "Server error (#{res.code}): #{res.message}\nThis might be a temporary issue.",
          status: res.code.to_i, response: res
        )

      else
        raise APIError.new("HTTP #{res.code}: #{res.message}", status: res.code.to_i, response: res)
      end
    end

    def parse_json(body, path)
      return {} if body.nil? || body.strip.empty?

      JSON.parse(body)
    rescue JSON::ParserError => e
      raise ParseError.new("Failed to parse GitHub API response for #{path}: #{e.message}")
    end
  end
end
