# frozen_string_literal: true

require "test_helper"

class BitvavoItem::ImporterTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = BitvavoItem.create!(family: @family, name: "Bitvavo", api_key: "k", api_secret: "s")
    @provider = mock
    @provider.stubs(:account_history).returns({ "currentPage" => 1, "totalPages" => 1, "maxItems" => 100, "items" => [] })
    @provider.stubs(:balance).returns([])
    @provider.stubs(:staking_balance).returns([])
    @provider.stubs(:ticker_prices).returns([])
  end

  test "sums available, in-order and staked amounts into one asset and keeps EUR as cash" do
    @provider.stubs(:balance).returns([
      { "symbol" => "ETH", "available" => "0.3", "inOrder" => "0.1" },
      { "symbol" => "EUR", "available" => "50", "inOrder" => "0" }
    ])
    @provider.stubs(:staking_balance).returns([ { "symbol" => "ETH", "amount" => "0.6" } ])
    @provider.stubs(:ticker_prices).returns([
      { "market" => "ETH-EUR", "price" => "2000" },
      { "market" => "BTC-EUR", "price" => "60000" }
    ])

    assert_difference "@item.bitvavo_accounts.count", 1 do
      import
    end

    account = @item.bitvavo_accounts.first
    assert_equal "combined", account.account_id
    assert_equal "combined", account.account_type
    assert_equal "EUR", account.currency
    assert_equal BigDecimal("2050"), account.current_balance
    assert_equal "50.0", account.raw_payload["cash_eur"]
    assert_equal "fresh", account.raw_payload["staking_balance_status"]
    assert_equal [ "ETH" ], account.raw_payload["assets"].map { |asset| asset["symbol"] }

    eth = account.raw_payload["assets"].first
    assert_equal({ "available" => "0.3", "in_order" => "0.1", "staked" => "0.6", "total" => "1.0" },
                 eth.slice("available", "in_order", "staked", "total"))
    assert_equal "2000.0", eth["price_eur"]
    assert_equal "2000.0", eth["value_eur"]
    assert_equal "exact", eth["price_status"]
    assert_equal "bitvavo_ticker", eth["price_source"]
    assert_equal [ "ETH" ], account.institution_metadata["assets"]
    assert_equal false, account.extra.dig("bitvavo", "staking_carried_forward")
  end

  test "counts a coin held only in fixed staking" do
    @provider.stubs(:balance).returns([ { "symbol" => "EUR", "available" => "10", "inOrder" => "0" } ])
    @provider.stubs(:staking_balance).returns([ { "symbol" => "SOL", "amount" => "2" } ])
    @provider.stubs(:ticker_prices).returns([ { "market" => "SOL-EUR", "price" => "100" } ])

    import

    sol = assets.find { |asset| asset["symbol"] == "SOL" }
    assert_equal "2.0", sol["total"]
    assert_equal "0.0", sol["available"]
    assert_equal "2.0", sol["staked"]
    assert_equal BigDecimal("210"), @item.bitvavo_accounts.first.current_balance
  end

  test "falls back to the security's latest stored price, converted to EUR, and marks it stale" do
    security = Security.create!(ticker: "CRYPTO:XYZ", name: "XYZ", exchange_operating_mic: "BNCX", price_provider: "binance_public")
    security.prices.create!(date: 3.days.ago.to_date, price: 1, currency: "USD")
    security.prices.create!(date: 2.days.ago.to_date, price: 10, currency: "USD")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 2.days.ago.to_date, rate: 0.9)
    @provider.stubs(:balance).returns([ { "symbol" => "XYZ", "available" => "4", "inOrder" => "0" } ])
    @provider.stubs(:ticker_prices).returns([ { "market" => "XYZ-EUR", "price" => "1,5" } ])

    2.times { import }

    xyz = assets.first
    assert_equal "stale", xyz["price_status"]
    assert_equal "stored_price", xyz["price_source"]
    assert_equal BigDecimal("9"), BigDecimal(xyz["price_eur"])
    assert_equal BigDecimal("36"), BigDecimal(xyz["value_eur"])
    assert_equal [ "XYZ" ], @item.bitvavo_accounts.first.extra.dig("bitvavo", "stale_prices")
    log = DebugLogEntry.where(family: @family, provider_key: "bitvavo", message: "Using stored prices for Bitvavo holdings").sole
    assert_equal [ "XYZ" ], log.metadata["symbols"]
  end

  test "marks a coin without a ticker or stored price as missing and leaves it out of the balance" do
    @provider.stubs(:balance).returns([
      { "symbol" => "NOPRICE", "available" => "5", "inOrder" => "0" },
      { "symbol" => "EUR", "available" => "20", "inOrder" => "0" }
    ])
    # A malformed ticker price is no price, not a sync failure.
    @provider.stubs(:ticker_prices).returns([ { "market" => "NOPRICE-EUR", "price" => "1,5" } ])
    DebugLogEntry.expects(:capture).with(has_entries(
      level: "warn", provider_key: "bitvavo", metadata: has_entries(symbols: [ "NOPRICE" ])
    )).once

    import
    import # still missing: not captured again

    asset = assets.first
    assert_equal "missing", asset["price_status"]
    assert_nil asset["price_eur"]
    assert_nil asset["price_source"]
    assert_equal "0.0", asset["value_eur"]
    assert_equal BigDecimal("20"), @item.bitvavo_accounts.first.current_balance
    assert_equal [ "NOPRICE" ], @item.bitvavo_accounts.first.extra.dig("bitvavo", "missing_prices")
  end

  test "a failing price lookup captures the link and flags the missing price" do
    import
    link = @item.bitvavo_accounts.first.ensure_account_provider!(accounts(:crypto))
    @provider.stubs(:balance).returns([ { "symbol" => "XYZ", "available" => "1", "inOrder" => "0" } ])
    BitvavoAccount::SecurityResolver.stubs(:resolve).raises(StandardError, "lookup failed")

    import

    assert_equal "missing", assets.first["price_status"]
    entry = DebugLogEntry.find_by!(family: @family, provider_key: "bitvavo", account_provider: link,
                                  message: "Failed to look up a stored Bitvavo price")
    assert_equal "XYZ", entry.metadata["symbol"]
  end

  test "a failed balance request writes nothing" do
    @provider.stubs(:balance).returns([ { "symbol" => "EUR", "available" => "50", "inOrder" => "0" } ])
    import
    before = @item.bitvavo_accounts.first.raw_payload

    @provider.stubs(:balance).raises(Provider::Bitvavo::ApiError, "Bitvavo API request failed (HTTP 500)")

    assert_raises(Provider::Bitvavo::ApiError) { import }
    assert_equal before, @item.bitvavo_accounts.first.reload.raw_payload
  end

  test "a malformed balance row writes nothing" do
    @provider.stubs(:balance).returns([ { "symbol" => "EUR", "available" => "50", "inOrder" => "0" } ])
    import
    before = @item.bitvavo_accounts.first.raw_payload

    @provider.stubs(:balance).returns([ { "symbol" => "BTC", "available" => "-1", "inOrder" => "0" } ])

    assert_raises(BitvavoItem::Importer::MalformedResponseError) { import }
    assert_equal before, @item.bitvavo_accounts.first.reload.raw_payload
  end

  test "missing and null amounts never overwrite a balance snapshot" do
    valid = { "symbol" => "EUR", "available" => "50", "inOrder" => "0" }
    @provider.stubs(:balance).returns([ valid ])
    import
    account = @item.bitvavo_accounts.first
    before = account.raw_payload

    %w[available inOrder].each do |field|
      [ valid.except(field), valid.merge(field => nil) ].each do |row|
        @provider.stubs(:balance).returns([ row ])
        assert_raises(BitvavoItem::Importer::MalformedResponseError) { import }
        assert_equal before, account.reload.raw_payload
      end
    end
  end

  test "incomplete staking rows require a previous snapshot and retain its quantity" do
    @provider.stubs(:staking_balance).returns([ { "symbol" => "ETH", "amount" => nil } ])
    assert_raises(BitvavoItem::Importer::StakingBalanceUnavailableError) { import }
    assert_empty @item.bitvavo_accounts

    @provider.stubs(:staking_balance).returns([ { "symbol" => "ETH", "amount" => "1" } ])
    @provider.stubs(:ticker_prices).returns([ { "market" => "ETH-EUR", "price" => "2000" } ])
    import
    @provider.stubs(:staking_balance).returns([ { "symbol" => "ETH" } ])
    assert_equal "carried_forward", import[:staking_balance_status]
    assert_equal "1.0", assets.first["total"]
    assert_equal 2000, @item.bitvavo_accounts.first.reload.current_balance

    @provider.stubs(:staking_balance).returns([ { "symbol" => "ETH", "amount" => "0" } ])
    assert_equal "fresh", import[:staking_balance_status]
    assert_empty assets
  end

  test "a failed staking balance request carries the previous staked amounts forward" do
    @provider.stubs(:balance).returns([ { "symbol" => "ETH", "available" => "0.3", "inOrder" => "0" } ])
    @provider.stubs(:staking_balance).returns([ { "symbol" => "ETH", "amount" => "0.6" } ])
    @provider.stubs(:ticker_prices).returns([ { "market" => "ETH-EUR", "price" => "2000" } ])
    import

    @provider.stubs(:staking_balance).raises(Provider::Bitvavo::ApiError, "Bitvavo API request failed: Net::ReadTimeout")
    DebugLogEntry.expects(:capture).with(has_entries(
      category: "provider_sync_error",
      level: "warn",
      provider_key: "bitvavo",
      family: @family,
      metadata: has_entries(bitvavo_item_id: @item.id, error_class: "Provider::Bitvavo::ApiError")
    )).once

    result = import

    assert_equal "carried_forward", result[:staking_balance_status]
    account = @item.bitvavo_accounts.first
    assert_equal "carried_forward", account.raw_payload["staking_balance_status"]
    assert_equal [ { "symbol" => "ETH", "amount" => "0.6" } ], account.raw_payload["staking_balance"]
    assert_equal "0.9", assets.first["total"]
    assert_equal true, account.extra.dig("bitvavo", "staking_carried_forward")
  end

  test "a failed staking balance request with nothing to carry forward writes nothing" do
    @provider.stubs(:staking_balance).raises(Provider::Bitvavo::ApiError, "Service unavailable")

    assert_raises(BitvavoItem::Importer::StakingBalanceUnavailableError) { import }
    assert_empty @item.bitvavo_accounts
  end

  test "staking access failures on first sync retain their actionable error" do
    Provider::Bitvavo::CREDENTIAL_ERRORS.each do |error|
      @provider.stubs(:staking_balance).raises(error)
      assert_raises(error) { import }
    end
    assert_empty @item.bitvavo_accounts
  end

  test "an empty wallet is written as an empty asset list" do
    import

    account = @item.bitvavo_accounts.first
    assert_equal [], account.raw_payload["assets"]
    assert_equal "0.0", account.raw_payload["cash_eur"]
    assert_equal 0, account.current_balance
  end

  test "stores a snapshot summary on the item" do
    @provider.stubs(:balance).returns([ { "symbol" => "BTC", "available" => "0.01", "inOrder" => "0" } ])
    @provider.stubs(:ticker_prices).returns([ { "market" => "BTC-EUR", "price" => "60000" } ])

    import

    assert_equal [ "BTC" ], @item.reload.raw_payload["asset_symbols"]
    assert_equal "fresh", @item.raw_payload["staking_balance_status"]
  end

  test "fetches the entire bounded history with one cutoff, strips addresses and orders unique rows chronologically" do
    travel_to Time.utc(2025, 6, 1, 12) do
      start = 2.days.ago
      @item.update!(sync_start_date: start)
      bounds = { from: start.to_i * 1000, to: Time.current.to_i * 1000, max_items: 100 }
      rows = 101.times.map do |i|
        { "transactionId" => "id-%03d" % i, "executedAt" => (start + (i / 2).minutes).iso8601, "type" => "deposit" }
      end
      @provider.expects(:account_history).with(**bounds, page: 1).returns(page(1, 2, rows.reverse.first(100)))
      @provider.expects(:account_history).with(**bounds, page: 2).returns(page(2, 2, [ rows[1], rows.first.merge("address" => "private") ]))
      import
      payload = @item.bitvavo_accounts.sole.raw_transactions_payload
      assert_equal rows, payload["history"]
      assert_equal bounds.values_at(:from, :to).map(&:to_s), payload.values_at("from_date_ms", "to_date_ms")
      assert DebugLogEntry.exists?(message: "Duplicate Bitvavo history row", family: @family)
    end
  end

  test "conflicting versions of a transaction never replace either snapshot" do
    import
    account = @item.bitvavo_accounts.sole
    previous = account.attributes.slice("raw_transactions_payload", "raw_payload")
    @provider.stubs(:balance).returns([ { "symbol" => "EUR", "available" => "77", "inOrder" => "0" } ])
    row = { "transactionId" => "x", "type" => "deposit", "receivedCurrency" => "EUR", "receivedAmount" => "77" }
    @provider.stubs(:account_history).returns(page(1, 1, [ row, row.merge("receivedAmount" => "7") ]))
    assert_raises(BitvavoItem::Importer::MalformedResponseError) { import }
    assert_equal previous, account.reload.attributes.slice(*previous.keys)
  end

  test "a malformed type cannot carry private data into the history snapshot" do
    row = { "transactionId" => "bad", "type" => { "address" => "private" } }
    @provider.stubs(:account_history).returns(page(1, 1, [ row ]))
    import
    assert_equal [ { "transactionId" => "bad" } ], @item.bitvavo_accounts.sole.raw_transactions_payload["history"]
  end

  test "nested fields cannot carry an address into a history row or change its direction" do
    row = { "transactionId" => "x", "type" => "buy", "executedAt" => Time.current.iso8601,
            "priceCurrency" => { "address" => "private" }, "receivedCurrency" => "ETH", "receivedAmount" => "1",
            "sentCurrency" => "EUR", "sentAmount" => "5" }
    @provider.stubs(:account_history).returns(page(1, 1, [ row ]))
    import
    stored = @item.bitvavo_accounts.sole.raw_transactions_payload["history"].sole
    refute_includes stored.to_s, "private"
    assert_equal "x", stored["transactionId"]
    assert_raises(KeyError) { BitvavoAccount::HistoryRow.new(stored) }
  end

  test "failure after the first page preserves both the old history and balance" do
    import
    account = @item.bitvavo_accounts.sole
    previous = account.attributes.slice("raw_transactions_payload", "raw_payload")
    @provider.stubs(:balance).returns([ { "symbol" => "EUR", "available" => "77", "inOrder" => "0" } ])
    @provider.expects(:account_history).with(has_entries(from: 0, page: 1)).returns(page(1, 2, 100.times.map { |i| { "transactionId" => i.to_s } }))
    @provider.expects(:account_history).with(has_entries(from: 0, page: 2)).raises(Provider::Bitvavo::PermissionError)
    assert_raises(Provider::Bitvavo::PermissionError) { import }
    assert_equal previous, account.reload.attributes.slice(*previous.keys)
  end

  test "invalid envelopes, incomplete pages, and missing ids never replace history" do
    import
    account = @item.bitvavo_accounts.sole
    previous = account.raw_transactions_payload
    [ {}, page(2, 1, []), page(1, 2, []), page(1, 1, [ {} ]), page(1, 1, [ nil ]) ].each do |bad_page|
      @provider.stubs(:account_history).returns(bad_page)
      assert_raises(BitvavoItem::Importer::MalformedResponseError) { import }
      assert_equal previous, account.reload.raw_transactions_payload
    end
  end

  test "rejects a full first page over the page cap before requesting another page" do
    import
    account = @item.bitvavo_accounts.sole
    previous = account.raw_transactions_payload
    rows = 100.times.map { |i| { "transactionId" => i.to_s } }
    @provider.unstub(:account_history)
    @provider.expects(:account_history).with(has_entries(page: 1)).returns(page(1, BitvavoItem::History::MAX_PAGES + 1, rows))
    error = assert_raises(BitvavoItem::Importer::MalformedResponseError) { import }
    assert_equal "Bitvavo history page cap exceeded", error.message
    log = DebugLogEntry.find_by!(family: @family, message: "Incomplete Bitvavo history page")
    assert_equal error.message, log.metadata["reason"]
    assert_equal previous, account.reload.raw_transactions_payload
  end

  private
    def page(number, total, rows)
      { "currentPage" => number, "totalPages" => total, "items" => rows, "maxItems" => 100 }
    end

    def import
      BitvavoItem::Importer.new(@item, bitvavo_provider: @provider).import
    end

    def assets
      @item.bitvavo_accounts.first.reload.raw_payload["assets"]
    end
end
