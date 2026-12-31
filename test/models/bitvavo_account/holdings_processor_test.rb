# frozen_string_literal: true

require "test_helper"

class BitvavoAccount::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "EUR")
    @item = BitvavoItem.create!(family: @family, name: "Bitvavo", api_key: "k", api_secret: "s")
    @bitvavo_account = @item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 0,
      raw_payload: { "cash_eur" => "0", "assets" => [] }
    )
    @account = Account.create_from_bitvavo_account(@bitvavo_account)
    @account_provider = @bitvavo_account.ensure_account_provider!(@account)
    @eth = security("ETH")
  end

  # The worked example: 0.3 ETH available, 0.1 in an open order and 0.6 locked
  # in fixed staking are one 1.0 ETH position. With €50 cash and ETH at €2,000
  # the account is worth €2,050, of which €50 is cash.
  test "the worked example reconciles after the account sync" do
    provider = mock
    provider.stubs(:account_history).returns({ "currentPage" => 1, "totalPages" => 1, "maxItems" => 100, "items" => [] })
    provider.stubs(:balance).returns([
      { "symbol" => "ETH", "available" => "0.3", "inOrder" => "0.1" },
      { "symbol" => "EUR", "available" => "50", "inOrder" => "0" }
    ])
    provider.stubs(:staking_balance).returns([ { "symbol" => "ETH", "amount" => "0.6" } ])
    provider.stubs(:ticker_prices).returns([ { "market" => "ETH-EUR", "price" => "2000" } ])
    BitvavoItem::Importer.new(@item, bitvavo_provider: provider).import

    result = BitvavoAccount::Processor.new(@bitvavo_account.reload).process
    assert_equal true, result[:success], result.inspect

    holdings = @account.holdings.where(date: Date.current, account_provider_id: @account_provider.id)
    assert_equal 1, holdings.count
    holding = holdings.first
    assert_equal @eth, holding.security
    assert_equal BigDecimal("1"), holding.qty
    assert_equal BigDecimal("2000"), holding.price
    assert_equal BigDecimal("2000"), holding.amount
    assert_equal "EUR", holding.currency
    assert_equal "bitvavo_ETH_#{Date.current}", holding.external_id

    Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
    today = @account.balances.find_by!(date: Date.current, currency: "EUR")
    assert_equal BigDecimal("2050"), today.end_balance
    assert_equal BigDecimal("50"), today.end_cash_balance
  end

  test "losing a same-day quote preserves the quantity and cash" do
    provider = mock
    provider.stubs(:account_history).returns({ "currentPage" => 1, "totalPages" => 1, "maxItems" => 100, "items" => [] })
    provider.stubs(:balance).returns([ { "symbol" => "EUR", "available" => "50", "inOrder" => "0" } ])
    provider.stubs(:staking_balance).returns([ { "symbol" => "ETH", "amount" => "1" } ])
    provider.stubs(:ticker_prices).returns([ { "market" => "ETH-EUR", "price" => "2000" } ], [])

    [ 2000, 0 ].each do |value|
      BitvavoItem::Importer.new(@item, bitvavo_provider: provider).import
      assert BitvavoAccount::Processor.new(@bitvavo_account.reload).process[:success]
      holding = @account.holdings.where(date: Date.current).sole
      assert_equal 1, holding.qty
      assert_equal value, holding.amount
      Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
      today = @account.balances.find_by!(date: Date.current, currency: "EUR")
      assert_equal 50 + value, today.end_balance
      assert_equal 50, today.end_cash_balance
    end
  end

  test "a new unpriced asset retains units through pricing and a later exit" do
    provider = mock
    provider.stubs(:account_history).returns({ "currentPage" => 1, "totalPages" => 1, "maxItems" => 100, "items" => [] })
    cash = { "symbol" => "EUR", "available" => "50", "inOrder" => "0" }
    coin = { "symbol" => "ETH", "available" => "2", "inOrder" => "0" }
    quote = { "market" => "ETH-EUR", "price" => "2000" }
    provider.stubs(:staking_balance).returns([])
    provider.stubs(:balance).returns([ cash, coin ], [ cash, coin ], [ cash ])
    provider.stubs(:ticker_prices).returns([], [ quote ], [ quote ])

    [ [ 2, 0, [ "ETH" ] ], [ 2, 4000, [] ], [ 0, 0, [] ] ].each do |units, value, missing|
      BitvavoItem::Importer.new(@item, bitvavo_provider: provider).import
      assert BitvavoAccount::Processor.new(@bitvavo_account.reload).process[:success]
      assert_equal missing, @bitvavo_account.extra.dig("bitvavo", "missing_prices")
      Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
      holding = @account.holdings.where(date: Date.current, security: @eth).sole
      assert_equal [ units, value ], [ holding.qty, holding.amount ]
      today = @account.balances.find_by!(date: Date.current, currency: "EUR")
      assert_equal [ 50 + value, 50 ], [ today.end_balance, today.end_cash_balance ]
      assert_empty @account.entries.trades
    end
  end

  test "a remapped position is only zeroed after the provider stops listing it" do
    snapshot("ETH" => { "total" => "1", "price_eur" => "2000", "value_eur" => "2000" })
    assert process[:success]
    other = security("OTHER")
    @account.holdings.sole.remap_security!(other)

    assert process[:success]
    holding = @account.holdings.sole
    assert_equal other, holding.security
    assert_equal @eth, holding.provider_security
    assert_equal 1, holding.qty

    snapshot({})
    assert process[:success]
    assert_equal other, holding.reload.security
    assert_equal 0, holding.qty
  end

  test "zeroes a coin the snapshot no longer lists" do
    btc = security("BTC")
    previous_holding(btc)
    snapshot("ETH" => { "total" => "1.0", "price_eur" => "2000", "value_eur" => "2000.0" })

    result = process

    assert_equal true, result[:success], result.inspect
    zero = @account.holdings.find_by!(security: btc, date: Date.current)
    assert_equal 0, zero.qty
    assert_equal 0, zero.amount
    assert_equal "bitvavo_absent_#{btc.id}_#{Date.current}", zero.external_id
  end

  test "the latest portfolio keeps an unpriced coin's current units alongside priced coins" do
    sol = security("SOL")
    previous_holding(sol)
    snapshot("SOL" => { "total" => "3.0", "price_eur" => nil, "value_eur" => "0.0", "price_status" => "missing" },
             "ETH" => { "total" => "1.0", "price_eur" => "2000", "value_eur" => "2000.0" })

    result = process

    assert_equal true, result[:success], result.inspect
    assert_equal({ sol.id => 3, @eth.id => 1 }, Holding::PortfolioSnapshot.new(@account.reload).to_h)
    assert_equal 0, @account.holdings.find_by!(security: sol, date: Date.current).amount
    assert_equal 2, @account.holdings.find_by!(security: sol, date: Date.yesterday).qty
  end

  test "an empty wallet zeroes every earlier holding" do
    previous_holding(@eth)

    assert_equal true, process[:success]
    assert_equal 0, @account.holdings.find_by!(security: @eth, date: Date.current).qty
  end

  # Unknown is not empty: zeroing on a snapshot without assets would wipe the
  # account on a failed fetch.
  test "a snapshot without assets writes nothing and reports a failure" do
    previous_holding(@eth)
    @bitvavo_account.update!(raw_payload: { "cash_eur" => "0" })

    result = nil
    assert_no_difference -> { @account.holdings.count } do
      result = process
    end

    assert_equal false, result[:success]
    assert_equal "holding", result[:failures].first[:kind]
  end

  test "converts values for a family in another currency" do
    @family.update!(currency: "USD")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    snapshot("ETH" => { "total" => "1.0", "price_eur" => "2000", "value_eur" => "2000.0" })

    assert_equal true, process[:success]

    holding = @account.holdings.find_by!(security: @eth, date: Date.current)
    assert_equal "USD", holding.currency
    assert_equal BigDecimal("2200"), holding.amount
    assert_equal BigDecimal("2200"), holding.price
  end

  test "writes nothing in EUR for another currency when no rate exists" do
    @family.update!(currency: "USD")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    snapshot("ETH" => { "total" => "1.0", "price_eur" => "2000", "value_eur" => "2000.0" })
    DebugLogEntry.expects(:capture).with(has_entries(provider_key: "bitvavo", level: "error")).once

    result = nil
    assert_no_difference -> { @account.holdings.count } do
      result = process
    end

    assert_equal false, result[:success]
    assert_equal "BitvavoAccount::EurConverter::ConversionUnavailableError", result[:failures].first[:error_class]
  end

  test "keeps the unrounded price of a small position" do
    snapshot("ETH" => { "total" => "0.000006", "price_eur" => "2000", "value_eur" => "0.01" })

    assert_equal true, process[:success]

    holding = @account.holdings.find_by!(security: @eth, date: Date.current)
    assert_equal BigDecimal("2000"), holding.price
    assert_equal BigDecimal("0.000006"), holding.qty
  end

  private

    def process
      BitvavoAccount::HoldingsProcessor.new(@bitvavo_account.reload).process
    end

    def security(symbol)
      Security.create!(ticker: "CRYPTO:#{symbol}", name: symbol, exchange_operating_mic: "BNCX", price_provider: "binance_public")
    end

    def snapshot(assets)
      @bitvavo_account.update!(raw_payload: {
        "cash_eur" => "0",
        "assets" => assets.map do |symbol, attributes|
          { "symbol" => symbol, "price_status" => "exact" }.merge(attributes)
        end
      })
    end

    def previous_holding(security)
      @account.holdings.create!(
        security: security,
        provider_security: security,
        qty: 2,
        amount: 100,
        currency: "EUR",
        date: Date.current - 1.day,
        price: 50,
        account_provider_id: @account_provider.id,
        external_id: "bitvavo_#{security.ticker.delete_prefix("CRYPTO:")}_#{Date.current - 1.day}"
      )
    end
end
