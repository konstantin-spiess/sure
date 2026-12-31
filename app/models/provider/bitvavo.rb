# frozen_string_literal: true

# Read-only Bitvavo client. All endpoints require at most the View permission.
class Provider::Bitvavo
  include HTTParty
  include SameOriginRedirects
  include Provider::RateLimitable  # fully qualified: Provider::Bitvavo does not inherit from Provider, unlike the other includers
  extend SslConfigurable

  class Error < StandardError
    attr_reader :error_code, :http_status

    def initialize(message = nil, error_code: nil, http_status: nil)
      super(message)
      @error_code = error_code
      @http_status = http_status
    end
  end
  class AuthenticationError < Error; end
  class PermissionError < Error; end
  class IpNotAllowedError < Error; end
  class ClockSkewError < Error; end
  class RateLimitError < Error; end
  class ApiError < Error; end

  CREDENTIAL_ERRORS = [ AuthenticationError, PermissionError, IpNotAllowedError ].freeze

  # Bitvavo's numeric errorCode is independent of the HTTP status.
  # For example, codes in the 200s indicate invalid parameters.
  ERROR_CLASSES = {
    300 => AuthenticationError, # the endpoint requires authentication
    301 => AuthenticationError, # the API key has an invalid length
    305 => AuthenticationError, # the API key is not active
    306 => AuthenticationError, # the API key's activation is not confirmed
    308 => AuthenticationError, # the signature format is invalid
    309 => AuthenticationError, # the signature is invalid (wrong secret)
    302 => ClockSkewError,      # the timestamp is not in milliseconds
    303 => ClockSkewError,      # the access window is out of range
    304 => ClockSkewError,      # the request arrived after the access window
    307 => IpNotAllowedError,   # this IP is not on the key's allowlist
    311 => PermissionError,     # the key lacks the read ("View") permission
    105 => RateLimitError       # the key's weight budget is used up
  }.freeze

  BASE_URL = "https://api.bitvavo.com"
  API_PREFIX = "/v2"

  # BITVAVO_MIN_REQUEST_INTERVAL controls request spacing independently of
  # the key's 1,000-point minute budget. Pause before exhausting the budget
  # to avoid an extra minute of blocking.
  MIN_REQUEST_INTERVAL = 0.1
  RATE_LIMIT_LOW_WATERMARK = 50
  RATE_LIMIT_WINDOW_SECONDS = 60
  RATE_LIMIT_BLOCK_SECONDS = 60
  RATE_LIMIT_RESET_MARGIN = 1

  # Bitvavo's default validity window for signed requests.
  ACCESS_WINDOW_MS = 10_000

  MAX_HISTORY_ITEMS = 100

  NETWORK_ERRORS = (Provider::HttpTransport::TRANSPORT_ERRORS + [ Errno::ECONNABORTED ]).freeze

  DECIMAL_FORMAT = /\A-?\d+(?:\.\d+)?\z/
  QUERY_STRING = /\?[^\s"'<>]*=[^\s"'<>]*/
  FILTERED = "[FILTERED]"
  ERROR_TEXT_LIMIT = 200

  base_uri BASE_URL
  # Even a same-origin redirect can change the signed request target.
  follow_redirects false
  # Net::HTTP would reuse a potentially expired timestamp on retry.
  # Let the client sign each attempt afresh.
  default_options.merge!({ open_timeout: 5, read_timeout: 20, max_retries: 0 }.merge(httparty_ssl_options))

  # Require plain decimals. "34,243".to_d silently returns 34, and
  # BigDecimal accepts both underscores and NaN.
  def self.parse_decimal(value)
    return nil if value.nil?
    return BigDecimal(value) if value.is_a?(Integer)
    return BigDecimal(value) if value.is_a?(String) && value.match?(DECIMAL_FORMAT)

    raise ApiError, "Bitvavo API returned a value that is not a plain decimal"
  end

  def initialize(api_key:, api_secret:)
    @api_key = api_key # pipelock:ignore user-supplied Bitvavo credential kept in memory for signed requests
    @api_secret = api_secret # pipelock:ignore user-supplied Bitvavo credential kept in memory for signed requests
  end

  def inspect
    "#<#{self.class.name}>"
  end

  # Flexible staking is included here. Fixed staking is reported separately.
  def balance
    signed_get("/balance", expect: Array)
  end

  def staking_balance
    signed_get("/stakingBalance", expect: Array)
  end

  # Always send both bounds (Time or Unix milliseconds) to avoid truncating
  # history. Omit the type filter because it rejects some valid activity types.
  def account_history(from:, to:, page:, max_items: MAX_HISTORY_ITEMS)
    from_ms = unix_ms(from, :from)
    to_ms = unix_ms(to, :to)
    raise ArgumentError, "from must not be after to" if from_ms > to_ms
    raise ArgumentError, "page must be a positive Integer" unless page.is_a?(Integer) && page.positive?
    unless max_items.is_a?(Integer) && max_items.between?(1, MAX_HISTORY_ITEMS)
      raise ArgumentError, "max_items must be an Integer from 1 to #{MAX_HISTORY_ITEMS}"
    end

    signed_get(
      "/account/history",
      { "fromDate" => from_ms, "toDate" => to_ms, "page" => page, "maxItems" => max_items },
      expect: Hash
    )
  end

  def ticker_prices
    signed_get("/ticker/price", expect: Array)
  end

  def markets
    signed_get("/markets", expect: Array)
  end

  def assets
    signed_get("/assets", expect: Array)
  end

  private

    attr_reader :api_key, :api_secret

    # Sign public requests to use the key's budget and avoid the anonymous IP limit.
    def signed_get(path, params = {}, expect:)
      target = request_target(path, params)
      retried = false

      begin
        handle_response(send_signed_get(target), expect: expect)
      rescue RateLimitError => e
        raise if retried

        retried = true
        # Treat resetat as the budget reset. Allow another minute in case
        # the block outlasts the reset.
        wait = seconds_until_budget_reset + RATE_LIMIT_BLOCK_SECONDS + RATE_LIMIT_RESET_MARGIN
        capture_rate_limit(e, path, wait)
        wait_for_rate_limit(wait)
        retry
      end
    end

    def request_target(path, params)
      query = URI.encode_www_form(params)
      query.empty? ? "#{API_PREFIX}#{path}" : "#{API_PREFIX}#{path}?#{query}"
    end

    # Keep request URLs out of error messages while preserving the original cause.
    def send_signed_get(target)
      pause_for_rate_limit_budget
      throttle_request

      timestamp = current_timestamp_ms.to_s
      response = self.class.get(target, headers: auth_headers(timestamp, target))
      record_rate_limit(response)
      response
    rescue *NETWORK_ERRORS => e
      raise ApiError, "Bitvavo API request failed: #{e.class.name}"
    end

    def auth_headers(timestamp, target)
      {
        "Bitvavo-Access-Key" => api_key,
        "Bitvavo-Access-Timestamp" => timestamp,
        "Bitvavo-Access-Signature" => sign(timestamp, "GET", target),
        "Bitvavo-Access-Window" => ACCESS_WINDOW_MS.to_s
      }
    end

    # Sign the exact request target, including /v2 and the encoded query string.
    def sign(timestamp, method, target, body = "")
      OpenSSL::HMAC.hexdigest("SHA256", api_secret, "#{timestamp}#{method}#{target}#{body}")
    end

    def current_timestamp_ms
      (Time.current.to_r * 1000).to_i
    end

    def unix_ms(value, name)
      ms =
        case value
        when Integer then value
        when Time, DateTime then (value.to_time.to_r * 1000).to_i
        else raise ArgumentError, "#{name} must be a Time or Unix milliseconds"
        end
      raise ArgumentError, "#{name} must not be negative" if ms.negative?

      ms
    end

    def record_rate_limit(response)
      headers = response.headers || {}
      @rate_limit_remaining = Integer(headers["bitvavo-ratelimit-remaining"].to_s, exception: false)
      reset_at_ms = Integer(headers["bitvavo-ratelimit-resetat"].to_s, exception: false)
      @rate_limit_reset_at = reset_at_ms && Time.zone.at(Rational(reset_at_ms, 1000))
    end

    # Runs before the interval throttle, so a long pause does not count as
    # spacing between this request and the next.
    def pause_for_rate_limit_budget
      return if @rate_limit_remaining.nil? || @rate_limit_remaining >= RATE_LIMIT_LOW_WATERMARK

      wait_for_rate_limit(seconds_until_budget_reset + RATE_LIMIT_RESET_MARGIN)
    end

    # Cap the estimated time to reset at one window, even for a bad header.
    def seconds_until_budget_reset
      return RATE_LIMIT_WINDOW_SECONDS unless @rate_limit_reset_at

      (@rate_limit_reset_at - Time.current).clamp(0, RATE_LIMIT_WINDOW_SECONDS)
    end

    def wait_for_rate_limit(seconds)
      @rate_limit_remaining = nil
      Rails.logger.info("Bitvavo API: waiting #{seconds.round(1)}s for the rate-limit budget to reset")
      sleep(seconds)
    end

    # Log the block before retrying so a successful retry cannot hide it.
    def capture_rate_limit(error, path, wait)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Bitvavo API rate limit exceeded; retrying once after the block",
        source: self.class.name,
        provider_key: "bitvavo",
        metadata: {
          endpoint: "#{API_PREFIX}#{path}",
          http_status: error.http_status,
          error_code: error.error_code,
          wait_seconds: wait.round(1)
        }.compact
      )
    end

    # A successful HTTP response can still contain a Bitvavo error.
    def handle_response(response, expect:)
      status = response.code.to_i
      body = parse_json(response.body)

      raise classified_error(body, status) if body.is_a?(Hash) && body.key?("errorCode")
      raise RateLimitError.new("Bitvavo API rate limit exceeded", http_status: status) if status == 429
      raise ApiError.new("Bitvavo API request failed (HTTP #{status})", http_status: status) unless status.between?(200, 299)
      raise ApiError.new("Bitvavo API returned a malformed response", http_status: status) unless body.is_a?(expect)

      body
    end

    def parse_json(raw)
      JSON.parse(raw.to_s)
    rescue JSON::ParserError
      nil
    end

    def classified_error(body, status)
      code = Integer(body["errorCode"].to_s, exception: false)
      text = sanitized_error_text(body["error"])

      message = code ? "Bitvavo API error #{code}" : "Bitvavo API error"
      message = "#{message}: #{text}" if text.present?

      ERROR_CLASSES.fetch(code, ApiError).new(message, error_code: code, http_status: status)
    end

    # Provider errors can echo credentials or query strings into sync logs.
    # Long hex strings may contain keys or signatures.
    def sanitized_error_text(text)
      return nil unless text.is_a?(String)

      sanitized = [ api_key, api_secret ].map(&:to_s).compact_blank.reduce(text) do |memo, secret|
        memo.gsub(secret, FILTERED)
      end
      sanitized.gsub(/\h{32,}/, FILTERED).gsub(QUERY_STRING, "?#{FILTERED}").squish.truncate(ERROR_TEXT_LIMIT)
    end
end
