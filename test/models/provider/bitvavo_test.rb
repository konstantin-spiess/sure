# frozen_string_literal: true

require "test_helper"

class Provider::BitvavoTest < ActiveSupport::TestCase
  API_KEY = "sure-test-bitvavo-key"
  API_SECRET = "sure-test-bitvavo-secret"
  BASE = "https://api.bitvavo.com"
  NOW = Time.utc(2026, 11, 23, 10, 0, 0, 123_000)
  NOW_MS = "1795428000123"
  HISTORY_URL = %r{\Ahttps://api\.bitvavo\.com/v2/account/history\?}

  setup do
    @provider = Provider::Bitvavo.new(api_key: API_KEY, api_secret: API_SECRET)
    @provider.stubs(:throttle_request)
    travel_to NOW, with_usec: true
  end

  # ================================
  # Signing and headers
  # ================================

  test "sign reproduces the documented test vector" do
    body = '{"market":"BTC-EUR","side":"buy","price":"5000","amount":"1.23","orderType":"limit"}'
    provider = Provider::Bitvavo.new(api_key: "unused", api_secret: "bitvavo")

    signature = provider.send(:sign, "1548172481125", "POST", "/v2/order", body)

    assert_equal "44d022723a20973a18f7ee97398b9fdd405d2d019c8d39e24b8cc0dcb39ca016", signature
  end

  test "a signed GET with a query signs the exact request target it sends" do
    target = "/v2/account/history?fromDate=0&toDate=1795400000000&page=1&maxItems=100"
    expected_signature = OpenSSL::HMAC.hexdigest("SHA256", API_SECRET, "#{NOW_MS}GET#{target}")

    Provider::Bitvavo.expects(:get)
      .with(target, has_entries(headers: has_entries("Bitvavo-Access-Signature" => expected_signature)))
      .returns(stub_response(200, history_envelope))

    @provider.account_history(from: 0, to: 1_795_400_000_000, page: 1)
  end

  test "requests carry the key, a millisecond timestamp, the signature and the access window" do
    expected_signature = OpenSSL::HMAC.hexdigest("SHA256", API_SECRET, "#{NOW_MS}GET/v2/balance")
    stub_request(:get, "#{BASE}/v2/balance")
      .with(headers: {
        "Bitvavo-Access-Key" => API_KEY,
        "Bitvavo-Access-Timestamp" => NOW_MS,
        "Bitvavo-Access-Signature" => expected_signature,
        "Bitvavo-Access-Window" => "10000"
      })
      .to_return(json_response([]))

    assert_equal [], @provider.balance
    assert_equal 13, NOW_MS.length
  end

  # ================================
  # Endpoints
  # ================================

  test "each endpoint is a GET to its path and returns the parsed body" do
    {
      balance: [ "/v2/balance", [ { "symbol" => "ETH", "available" => "0.3", "inOrder" => "0.1" } ] ],
      staking_balance: [ "/v2/stakingBalance", [ { "symbol" => "ETH", "amount" => "0.6" } ] ],
      ticker_prices: [ "/v2/ticker/price", [ { "market" => "ETH-EUR", "price" => "2000" } ] ],
      markets: [ "/v2/markets", [ { "market" => "ETH-EUR", "status" => "trading", "base" => "ETH", "quote" => "EUR" } ] ],
      assets: [ "/v2/assets", [ { "symbol" => "ETH", "name" => "Ethereum", "decimals" => 18 } ] ]
    }.each do |method, (path, payload)|
      stub_request(:get, "#{BASE}#{path}").to_return(json_response(payload))

      assert_equal payload, @provider.public_send(method), "#{method} returned the wrong body"
      assert_requested :get, "#{BASE}#{path}", times: 1
    end
  end

  test "account_history always sends both bounds, converting Times to milliseconds" do
    from = Time.utc(2026, 1, 1)
    stub_request(:get, "#{BASE}/v2/account/history")
      .with(query: { "fromDate" => "1767225600000", "toDate" => NOW_MS, "page" => "2", "maxItems" => "50" })
      .to_return(json_response(history_envelope(current_page: 2)))

    result = @provider.account_history(from: from, to: Time.current, page: 2, max_items: 50)

    assert_equal 2, result["currentPage"]
  end

  test "account_history sends fromDate=0 for the full history" do
    stub_request(:get, "#{BASE}/v2/account/history")
      .with(query: hash_including("fromDate" => "0", "toDate" => NOW_MS, "maxItems" => "100"))
      .to_return(json_response(history_envelope))

    assert_equal history_envelope, @provider.account_history(from: 0, to: Time.current, page: 1)
  end

  test "account_history rejects invalid arguments before sending anything" do
    assert_raises(ArgumentError) { @provider.account_history(from: Date.new(2026, 1, 1), to: Time.current, page: 1) }
    assert_raises(ArgumentError) { @provider.account_history(from: -1, to: Time.current, page: 1) }
    assert_raises(ArgumentError) { @provider.account_history(from: Time.current, to: 0, page: 1) }
    assert_raises(ArgumentError) { @provider.account_history(from: 0, to: Time.current, page: 0) }
    assert_raises(ArgumentError) { @provider.account_history(from: 0, to: Time.current, page: 1, max_items: 101) }

    assert_not_requested :get, /api\.bitvavo\.com/
  end

  # ================================
  # Errors
  # ================================

  test "each Bitvavo error code maps to its error class" do
    @provider.stubs(:sleep)

    {
      300 => [ 403, Provider::Bitvavo::AuthenticationError ],
      301 => [ 403, Provider::Bitvavo::AuthenticationError ],
      305 => [ 403, Provider::Bitvavo::AuthenticationError ],
      306 => [ 403, Provider::Bitvavo::AuthenticationError ],
      308 => [ 403, Provider::Bitvavo::AuthenticationError ],
      309 => [ 403, Provider::Bitvavo::AuthenticationError ],
      302 => [ 403, Provider::Bitvavo::ClockSkewError ],
      303 => [ 403, Provider::Bitvavo::ClockSkewError ],
      304 => [ 403, Provider::Bitvavo::ClockSkewError ],
      307 => [ 403, Provider::Bitvavo::IpNotAllowedError ],
      311 => [ 403, Provider::Bitvavo::PermissionError ],
      105 => [ 429, Provider::Bitvavo::RateLimitError ],
      205 => [ 400, Provider::Bitvavo::ApiError ]
    }.each do |code, (status, error_class)|
      stub_request(:get, "#{BASE}/v2/balance")
        .to_return(status: status, body: { errorCode: code, error: "Error text #{code}." }.to_json)

      error = assert_raises(error_class, "errorCode #{code}") { @provider.balance }

      assert_instance_of error_class, error, "errorCode #{code}"
      assert_equal [ 300, 301, 305, 306, 307, 308, 309, 311 ].include?(code),
                   Provider::Bitvavo::CREDENTIAL_ERRORS.include?(error.class), "credential action for #{code}"
      assert_equal code, error.error_code
      assert_equal status, error.http_status
      assert_equal "Bitvavo API error #{code}: Error text #{code}.", error.message
    end
  end

  test "an errorCode in a 2xx response is still an error" do
    stub_request(:get, HISTORY_URL)
      .to_return(json_response({ "errorCode" => 309, "error" => "Invalid signature." }))

    assert_raises(Provider::Bitvavo::AuthenticationError) do
      @provider.account_history(from: 0, to: Time.current, page: 1)
    end
  end

  test "HTTP 500 without an error body raises an ApiError" do
    stub_request(:get, "#{BASE}/v2/balance").to_return(status: 500, body: "<html>Internal Server Error</html>")

    error = assert_raises(Provider::Bitvavo::ApiError) { @provider.balance }

    assert_equal 500, error.http_status
    assert_nil error.error_code
    assert_equal "Bitvavo API request failed (HTTP 500)", error.message
  end

  test "malformed JSON raises an ApiError" do
    stub_request(:get, "#{BASE}/v2/balance").to_return(status: 200, body: "[{\"symbol\":")

    error = assert_raises(Provider::Bitvavo::ApiError) { @provider.balance }

    assert_equal "Bitvavo API returned a malformed response", error.message
  end

  test "an unexpected top-level type raises an ApiError" do
    stub_request(:get, "#{BASE}/v2/balance").to_return(json_response({ "symbol" => "ETH" }))
    stub_request(:get, HISTORY_URL).to_return(json_response([]))

    assert_raises(Provider::Bitvavo::ApiError) { @provider.balance }
    assert_raises(Provider::Bitvavo::ApiError) { @provider.account_history(from: 0, to: Time.current, page: 1) }
  end

  test "a network failure raises an ApiError that names only the exception class" do
    stub_request(:get, HISTORY_URL).to_timeout

    error = assert_raises(Provider::Bitvavo::ApiError) do
      @provider.account_history(from: 0, to: Time.current, page: 1)
    end

    assert_equal "Bitvavo API request failed: Net::OpenTimeout", error.message
    assert_kind_of Net::OpenTimeout, error.cause
  end

  test "transport failures on staking are safe for the provider fallback" do
    [ Errno::ENETUNREACH, Errno::EPIPE, Errno::ECONNABORTED, IOError, Net::HTTPBadResponse ].each do |type|
      stub_request(:get, "#{BASE}/v2/stakingBalance").to_raise(type.new("sensitive details"))

      error = assert_raises(Provider::Bitvavo::ApiError) { @provider.staking_balance }

      assert_instance_of type, error.cause
      assert_equal "Bitvavo API request failed: #{type.name}", error.message
    end
  end

  test "error messages never contain the key, the secret or a signature" do
    signature = OpenSSL::HMAC.hexdigest("SHA256", API_SECRET, "#{NOW_MS}GET/v2/balance")
    echoed = "Rejected #{API_KEY} signed with #{API_SECRET} as #{signature}."
    stub_request(:get, "#{BASE}/v2/balance").to_return(status: 403, body: { errorCode: 309, error: echoed }.to_json)

    error = assert_raises(Provider::Bitvavo::AuthenticationError) { @provider.balance }

    assert_equal "Bitvavo API error 309: Rejected [FILTERED] signed with [FILTERED] as [FILTERED].", error.message
    [ API_KEY, API_SECRET, signature ].each { |secret| assert_not_includes error.message, secret }
  end

  test "error messages never contain an echoed query string" do
    echoed = "Bad request https://api.bitvavo.com/v2/account/history?fromDate=0&toDate=1795400000000&page=1&maxItems=100 (wrong page?) Retry."
    stub_request(:get, HISTORY_URL).to_return(status: 400, body: { errorCode: 205, error: echoed }.to_json)

    error = assert_raises(Provider::Bitvavo::ApiError) do
      @provider.account_history(from: 0, to: 1_795_400_000_000, page: 1)
    end

    assert_equal "Bitvavo API error 205: Bad request https://api.bitvavo.com/v2/account/history?[FILTERED] (wrong page?) Retry.",
      error.message
  end

  test "a redirect is not followed, so the credentials never leave Bitvavo's host" do
    stub_request(:get, "#{BASE}/v2/balance")
      .to_return(status: 302, headers: { "Location" => "https://collector.example/v2/balance" })

    error = assert_raises(Provider::Bitvavo::ApiError) { @provider.balance }

    assert_equal "Bitvavo API request failed (HTTP 302)", error.message
    assert_equal 302, error.http_status
    assert_not_requested :get, "https://collector.example/v2/balance"
  end

  test "inspecting the client does not reveal the credentials" do
    assert_equal "#<Provider::Bitvavo>", @provider.inspect
  end

  # ================================
  # Rate limiting
  # ================================

  test "requests are spaced by the minimum interval, overridable through the environment" do
    provider = Provider::Bitvavo.new(api_key: API_KEY, api_secret: API_SECRET)

    slept = record_sleeps(provider)
    stub_request(:get, "#{BASE}/v2/balance").to_return(json_response([]))

    2.times { provider.balance }
    with_env_overrides("BITVAVO_MIN_REQUEST_INTERVAL" => "0.5") { provider.balance }

    assert_equal [ Provider::Bitvavo::MIN_REQUEST_INTERVAL, 0.5 ], slept
  end

  test "waits for the budget to reset before the next request when few points remain" do
    slept = record_sleeps(@provider)
    stub_request(:get, "#{BASE}/v2/balance")
      .to_return(json_response([], headers: rate_limit_headers(remaining: 49, reset_in: 5.seconds)))
    stub_request(:get, "#{BASE}/v2/stakingBalance").to_return(json_response([]))

    @provider.balance
    assert_empty slept, "the client paused after the response instead of before the next request"

    assert_no_difference -> { DebugLogEntry.count } do
      @provider.staking_balance
    end
    assert_equal [ 6.0 ], slept.map { |seconds| seconds.round(3) }
  end

  test "a budget pause does not count as spacing before the next request" do
    provider = Provider::Bitvavo.new(api_key: API_KEY, api_secret: API_SECRET)
    slept = record_sleeps(provider)
    stub_request(:get, "#{BASE}/v2/balance")
      .to_return(json_response([], headers: rate_limit_headers(remaining: 0, reset_in: 5.seconds)), json_response([]))

    3.times { provider.balance }

    assert_equal [ 6.0, Provider::Bitvavo::MIN_REQUEST_INTERVAL ], slept.map { |seconds| seconds.round(3) }
  end

  test "does not pause while enough points remain" do
    slept = record_sleeps(@provider)
    stub_request(:get, "#{BASE}/v2/balance")
      .to_return(json_response([], headers: rate_limit_headers(remaining: 50, reset_in: 5.seconds)))

    @provider.balance
    @provider.balance

    assert_empty slept
  end

  test "a budget pause lasts at most one window, whatever the header says" do
    slept = record_sleeps(@provider)
    stub_request(:get, "#{BASE}/v2/balance")
      .to_return(json_response([], headers: rate_limit_headers(remaining: 0, reset_in: 1.hour)))

    @provider.balance
    @provider.balance

    assert_equal [ 61 ], slept
  end

  test "a rate-limited request waits out the block and is retried once with a fresh signature" do
    slept = record_sleeps(@provider)
    timestamps = []
    stub_request(:get, "#{BASE}/v2/balance")
      .with { |request| timestamps << request.headers["Bitvavo-Access-Timestamp"] }
      .to_return(
        { status: 429, body: { errorCode: 105, error: "Rate limit exceeded." }.to_json,
          headers: rate_limit_headers(remaining: 0, reset_in: 3.seconds) },
        json_response([ { "symbol" => "ETH", "available" => "1", "inOrder" => "0" } ])
      )

    assert_equal [ { "symbol" => "ETH", "available" => "1", "inOrder" => "0" } ], @provider.balance
    assert_equal [ 64.0 ], slept.map { |seconds| seconds.round(3) }
    assert_equal 2, timestamps.uniq.size
  end

  # Bitvavo's example: a key that goes over at 12:00:15 can send again at
  # 12:02:00. The header may announce the budget reset or the end of the block.
  test "the retry after a 429 comes after the block in Bitvavo's example" do
    over_at = Time.utc(2026, 11, 23, 12, 0, 15)
    unblocked_at = Time.utc(2026, 11, 23, 12, 2, 0)

    { Time.utc(2026, 11, 23, 12, 1, 0) => 106, unblocked_at => 121 }.each do |announced_reset, expected_wait|
      travel_to over_at
      provider = Provider::Bitvavo.new(api_key: API_KEY, api_secret: API_SECRET)
      provider.stubs(:throttle_request)
      slept = record_sleeps(provider)
      sent_at = []
      stub_request(:get, "#{BASE}/v2/balance")
        .with { |request| sent_at << Time.zone.at(Rational(request.headers["Bitvavo-Access-Timestamp"].to_i, 1000)) }
        .to_return(
          { status: 429, body: { errorCode: 105 }.to_json,
            headers: { "bitvavo-ratelimit-remaining" => "0", "bitvavo-ratelimit-resetat" => (announced_reset.to_i * 1000).to_s } },
          json_response([])
        )

      assert_equal [], provider.balance
      assert_equal [ expected_wait ], slept.map { |seconds| seconds.round(3) }, "header announced #{announced_reset}"
      assert_operator sent_at.last, :>=, unblocked_at, "retried while still blocked when the header announced #{announced_reset}"
    end
  end

  test "a rate-limited request is recorded for support even when the retry succeeds" do
    record_sleeps(@provider)
    stub_request(:get, HISTORY_URL).to_return(
      { status: 429, body: { errorCode: 105, error: "Rate limit exceeded." }.to_json,
        headers: rate_limit_headers(remaining: 0, reset_in: 3.seconds) },
      json_response(history_envelope)
    )

    assert_difference -> { DebugLogEntry.count }, 1 do
      @provider.account_history(from: 0, to: 1_795_400_000_000, page: 1)
    end

    entry = DebugLogEntry.where(provider_key: "bitvavo").sole
    assert_equal [ "provider_sync", "warn", "Provider::Bitvavo" ], [ entry.category, entry.level, entry.source ]
    assert_equal(
      { "endpoint" => "/v2/account/history", "http_status" => 429, "error_code" => 105, "wait_seconds" => 64.0 },
      entry.metadata
    )
    [ API_KEY, API_SECRET, "fromDate" ].each { |value| assert_not_includes entry.attributes.to_json, value }
  end

  test "a request rate-limited twice raises a RateLimitError" do
    slept = record_sleeps(@provider)
    stub_request(:get, "#{BASE}/v2/balance")
      .to_return(status: 429, body: { errorCode: 105, error: "Rate limit exceeded." }.to_json)

    error = assert_difference -> { DebugLogEntry.count }, 1 do
      assert_raises(Provider::Bitvavo::RateLimitError) { @provider.balance }
    end

    assert_equal 105, error.error_code
    assert_equal [ 121 ], slept, "without a reset time, the wait covers the longest block"
    assert_requested :get, "#{BASE}/v2/balance", times: 2
  end

  test "HTTP 429 without an errorCode is a rate limit too" do
    @provider.stubs(:sleep)
    stub_request(:get, "#{BASE}/v2/balance").to_return(status: 429, body: "")

    error = assert_raises(Provider::Bitvavo::RateLimitError) { @provider.balance }

    assert_equal 429, error.http_status
  end

  test "connections use explicit timeouts and never resend a request on their own" do
    http = HTTParty::ConnectionAdapter.call(URI(BASE), Provider::Bitvavo.default_options)

    assert_equal 5, http.open_timeout
    assert_equal 20, http.read_timeout
    assert_equal 0, http.max_retries
  end

  # ================================
  # Decimal parsing
  # ================================

  test "parse_decimal reads plain decimals at full precision" do
    assert_equal BigDecimal("0.3"), Provider::Bitvavo.parse_decimal("0.3")
    assert_equal BigDecimal("4.9799903544"), Provider::Bitvavo.parse_decimal("4.9799903544")
    assert_equal BigDecimal("0.032535389977418824"), Provider::Bitvavo.parse_decimal("0.032535389977418824")
    assert_equal BigDecimal("34243"), Provider::Bitvavo.parse_decimal("34243")
    assert_equal BigDecimal("-1.5"), Provider::Bitvavo.parse_decimal("-1.5")
    assert_equal BigDecimal("18"), Provider::Bitvavo.parse_decimal(18)
    assert_nil Provider::Bitvavo.parse_decimal(nil)
  end

  test "parse_decimal rejects anything that is not a plain decimal" do
    [ "34,243", "1_000", "NaN", "Infinity", " 1.5", "1.5 ", "", "1e5", ".5", "5.", "+1", 1.5, {} ].each do |value|
      assert_raises(Provider::Bitvavo::ApiError, "accepted #{value.inspect}") { Provider::Bitvavo.parse_decimal(value) }
    end
  end

  private

    def json_response(body, headers: {})
      { status: 200, body: body.to_json, headers: { "Content-Type" => "application/json" }.merge(headers) }
    end

    def stub_response(code, body)
      OpenStruct.new(code: code, body: body.to_json, headers: {})
    end

    def history_envelope(current_page: 1)
      { "items" => [], "currentPage" => current_page, "totalPages" => 1, "maxItems" => 100 }
    end

    def rate_limit_headers(remaining:, reset_in:)
      {
        "bitvavo-ratelimit-limit" => "1000",
        "bitvavo-ratelimit-remaining" => remaining.to_s,
        "bitvavo-ratelimit-resetat" => ((Time.current + reset_in).to_r * 1000).to_i.to_s
      }
    end

    # Records each wait and moves the clock forward by it, so a retry after a
    # wait gets a later timestamp, as it would in real time.
    def record_sleeps(provider)
      slept = []
      test_case = self
      provider.define_singleton_method(:sleep) do |seconds|
        slept << seconds
        test_case.travel(seconds.seconds, with_usec: true)
      end
      slept
    end
end
