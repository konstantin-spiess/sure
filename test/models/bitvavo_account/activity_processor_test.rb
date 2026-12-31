# frozen_string_literal: true

require "test_helper"

class BitvavoAccount::ActivityProcessorTest < ActiveSupport::TestCase
  setup do
    @provider_account = bitvavo_accounts(:one)
    @item = @provider_account.bitvavo_item
    @item.family.update!(currency: "EUR")
    @account = Account.create_from_bitvavo_account(@provider_account)
    @provider_account.ensure_account_provider!(@account)
    @security = BitvavoAccount::SecurityResolver.resolve("ETH")
    Security.any_instance.stubs(:import_provider_prices)
    @date = Date.new(2024, 4, 3)
    @provider_account.update!(raw_payload: { "assets" => [], "cash_eur" => "0" })
  end

  test "cash and quantities replay to the snapshot across transfers, buys and both sell fee readings" do
    @security.prices.create!(date: @date, currency: "EUR", price: 4)
    activity = [
      row("a", "deposit", received: [ "EUR", "20" ], fees: [ "EUR", "0" ]),
      row("b", "sell", sent: [ "EUR", "4.98" ], received: [ "ETH", "1" ], price: "4.98", fees: [ "EUR", "0.02" ]),
      row("c", "deposit", received: [ "ETH", "4" ]),
      row("d", "convert_sell", sent: [ "ETH", "1" ], received: [ "EUR", "4" ], price: "4", fees: [ "EUR", "0.1" ]),
      row("e", "sell", sent: [ "ETH", "1" ], received: [ "EUR", "3.9" ], price: "4", fees: [ "EUR", "0.1" ]),
      row("f", "withdrawal", sent: [ "ETH", "2" ], fees: [ "ETH", "0.1" ]),
      row("g", "withdrawal", sent: [ "EUR", "3" ], fees: [ "EUR", "0.4" ]),
      row("h", "deposit", received: [ "EUR", "8" ], fees: [ "EUR", "0.2" ])
    ]
    snapshot("27.2", "0.9")
    store(activity)
    assert_empty process
    assert_equal %w[a b c d e f g g_fee h h_fee].map { |id| "bitvavo_#{id}" }, entries.order(:created_at).pluck(:external_id)
    assert_equal BigDecimal("27.2"), -entries.sum(:amount)
    assert_equal BigDecimal("0.9"), total_trade_quantity
    assert_empty metadata["history_mismatches"]
    assert_empty metadata["unposted"]
    assert_equal [ "funds_movement", "Contribution", -20 ], cash_entry("a")
    assert_equal [ "funds_movement", "Withdrawal", 3 ], cash_entry("g")
    assert_equal [ "standard", "Fee", BigDecimal("0.4") ], cash_entry("g_fee")
    assert_equal [ "standard", "Fee", BigDecimal("0.2") ], cash_entry("h_fee")
    assert_equal [ "Buy", 1, BigDecimal("4.98"), 5, BigDecimal("0.02"), "EUR" ], trade_entry("b")
    assert_equal [ "Sell", -1, 4, BigDecimal("-3.9"), BigDecimal("0.1"), "EUR" ], trade_entry("d")
    assert_equal trade_entry("d"), trade_entry("e")
    assert_equal [ "Transfer", 4, 4, 0, 0, "EUR" ], trade_entry("c")
    assert_equal [ "Transfer", BigDecimal("-2.1"), 4, 0, 0, "EUR" ], trade_entry("f")
    assert_equal "Withdrawal 2.1 ETH", entry("f").name
    assert_equal "0.1", entry("f").entryable.extra.dig("bitvavo", "fees_amount")
    refute DebugLogEntry.exists?(family: @item.family, message: "Bitvavo history differs from balance snapshot")

    entry("a").update!(name: "My deposit", user_modified: true)
    before = entries.order(:external_id).map { |e| [ e.attributes, e.entryable.attributes ] }
    assert_empty process
    assert_equal before, entries.order(:external_id).map { |e| [ e.attributes, e.entryable.attributes ] }
  end

  test "a real transaction id takes precedence over a generated fee id, even across imports" do
    withdrawal = row("x", "withdrawal", sent: [ "EUR", "10" ], fees: [ "EUR", "1" ])
    deposit = row("x_fee", "deposit", received: [ "EUR", "5" ])
    [ [ withdrawal, deposit ], [ withdrawal ] ].each do |history|
      store(history)
      assert_equal "x", process.sole[:transaction_id]
      assert_equal(-5, entries.sole.amount)
    end
  end

  test "a real transaction cannot reuse a previously booked fee id" do
    store([ row("x", "withdrawal", sent: [ "EUR", "10" ], fees: [ "EUR", "1" ]) ])
    assert_empty process
    store([ row("x_fee", "deposit", received: [ "EUR", "5" ]) ])
    assert_equal "x_fee", process.sole[:transaction_id]
    assert_equal [ "standard", "Fee", 1 ], cash_entry("x_fee")
  end

  test "restores a missing EUR fee without replacing an edited coin movement" do
    store([ row("x", "withdrawal", sent: [ "ETH", "2" ], fees: [ "EUR", "1" ]) ])
    assert_empty process
    entry("x").update!(name: "My transfer", user_modified: true)
    original = entry("x").attributes
    entry("x_fee").destroy!
    2.times { assert_empty process }
    assert_equal original, entry("x").attributes
    assert_equal [ "standard", "Fee", 1 ], cash_entry("x_fee")
    assert_equal 2, entries.count
  end

  test "uses the price evidence for included buy fees, derives an absent price and nets a coin fee" do
    store([
      row("a", "convert_buy", sent: [ "EUR", "10.1" ], received: [ "ETH", "2" ], price: "5", fees: [ "EUR", "0.1" ]),
      row("b", "buy", sent: [ "EUR", "10" ], received: [ "ETH", "2" ], fees: [ "ETH", "0.1" ])
    ])
    assert_empty process
    assert_equal [ "Buy", 2, 5, BigDecimal("10.1"), BigDecimal("0.1"), "EUR" ], trade_entry("a")
    assert_equal [ "Buy", BigDecimal("1.9"), 5, 10, BigDecimal("0.5"), "EUR" ], trade_entry("b")
  end

  test "warms one span per asset and heals only unprotected trades in their original currency" do
    @item.family.update!(currency: "USD")
    snapshot("0", "2")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 2)
    store([ row("a", "deposit", received: [ "ETH", "1" ]),
      row("b", "deposit", received: [ "ETH", "1" ], date: @date + 1) ])
    Security.any_instance.expects(:import_provider_prices).with(start_date: @date, end_date: @date + 1).twice
    assert_empty process
    a = entry("a")
    b = entry("b")
    assert_equal "USD", a.currency
    assert_equal 10, a.entryable.price
    assert a.entryable.extra.dig("bitvavo", "price_missing")
    b.update!(import_locked: true)

    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @date, rate: 3)
    @security.prices.create!(date: @date, price: 7, currency: "EUR")
    @security.prices.create!(date: @date + 1, price: 9, currency: "USD")
    assert_empty process
    assert_equal 21, a.entryable.reload.price
    refute a.entryable.extra.fetch("bitvavo").key?("price_missing")
    assert_equal 10, b.entryable.reload.price
    assert b.entryable.extra.dig("bitvavo", "price_missing")
  end

  test "locking and releasing principal change no entries and only the fixed reward adds units" do
    funding = row("cash", "deposit", received: [ "EUR", "30" ], date: 3.days.ago.to_date)
    buy = row("buy", "buy", sent: [ "EUR", "20" ], received: [ "ETH", "1" ], date: 2.days.ago.to_date)
    reward = row("reward", "fixed_staking", received: [ "ETH", "0.025" ], date: Date.yesterday)
    @security.prices.create!(date: Date.yesterday, currency: "EUR", price: 24)
    provider = mock
    provider.stubs(:ticker_prices).returns([ { "market" => "ETH-EUR", "price" => "40" } ])
    @item.stubs(:bitvavo_provider).returns(provider)

    [ [ "1", [] ], [ "0.4", [ { "symbol" => "ETH", "amount" => "0.6" } ] ], [ "1", [] ] ].each do |available, locked|
      sync_stake(provider, available, locked, [ buy, funding ])
      assert_equal 1, @account.holdings.sole.qty
      assert_equal 50, @account.reload.balance
      assert_equal 10, @account.cash_balance
      assert_equal %w[bitvavo_buy bitvavo_cash], entries.order(:external_id).pluck(:external_id)
    end

    2.times { sync_stake(provider, "1.025", [], [ reward, buy, funding ]) }
    assert_equal 3, entries.count
    assert_equal BigDecimal("1.025"), @account.holdings.sole.qty
    assert_equal 51, @account.reload.balance
    assert_equal 10, @account.cash_balance
    assert_equal [ "Dividend", BigDecimal("0.025"), 24, 0, 0, "EUR" ], trade_entry("reward")
    assert_equal "Staking reward 0.025 ETH", entry("reward").name

    Balance::Materializer.new(@account, strategy: :reverse).materialize_balances
    assert_equal 24, HoldingLot.find_by!(source_entry_id: entry("reward").id).unit_cost
    assert_equal [ 10, 10 ], @account.balances.where(date: 2.days.ago.to_date..Date.yesterday).pluck(:end_cash_balance)
    totals = InvestmentStatement::Totals.new(@item.family, account_ids: [ @account.id ], date_range: Date.yesterday..Date.current).call
    assert_equal 1, totals[:trades_count]
    assert_equal [ 0, 0 ], totals.values_at(:dividends, :interest)
  end

  test "flexible rewards retain tiny quantities and recover a missing price in the family currency" do
    @item.family.update!(currency: "USD")
    store([ row("flex", "staking", received: [ "ETH", "0.000000001234567891" ]) ])
    Security.any_instance.expects(:import_provider_prices).with(start_date: @date, end_date: @date).twice
    assert_empty process
    trade = entry("flex").entryable
    assert_equal [ "Dividend", BigDecimal("0.000000001234567891"), 0, 0, 0, "USD" ], trade_entry("flex")
    assert trade.extra.dig("bitvavo", "price_missing")

    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @date, rate: 2)
    @security.prices.create!(date: @date, currency: "EUR", price: 17)
    assert_empty process
    assert_equal 1, entries.count
    assert_equal 34, trade.reload.price
    assert_equal "USD", trade.currency
    refute trade.extra.fetch("bitvavo").key?("price_missing")
  end

  test "cancelled withdrawals restore each asset once and LiteBit funds arrive as deposits" do
    @security.prices.create!(date: @date, currency: "EUR", price: 13)
    snapshot("8", "3")
    store([
      row("cash", "external_transferred_funds", received: [ "EUR", "8" ]),
      row("coin", "external_transferred_funds", received: [ "ETH", "3" ]),
      row("cash-out", "withdrawal", sent: [ "EUR", "4" ]),
      row("coin-out", "withdrawal", sent: [ "ETH", "1" ]),
      row("cash-back", "withdrawal_cancelled", received: [ "EUR", "4" ]),
      row("coin-back", "withdrawal_cancelled", received: [ "ETH", "1" ])
    ])
    2.times { assert_empty process }
    assert_equal 6, entries.count
    assert_equal [ "funds_movement", "Contribution", -8 ], cash_entry("cash")
    assert_equal [ "funds_movement", "Contribution", -4 ], cash_entry("cash-back")
    assert_equal [ "Transfer", 3, 13, 0, 0, "EUR" ], trade_entry("coin")
    assert_equal [ "Transfer", 1, 13, 0, 0, "EUR" ], trade_entry("coin-back")
    assert_empty metadata["unposted"]
    assert_empty metadata["unknown_types"]
    assert_empty metadata["history_mismatches"]
  end

  { "fifo" => 3, "average" => 5 }.each do |method, gain|
    test "backfilled rewards precede same-day purchases and sales under #{method} cost" do
      @account.update!(cost_basis_method: method)
      date = Date.yesterday
      @security.prices.create!(date: date, currency: "EUR", price: 12)
      funding = row("cash", "deposit", received: [ "EUR", "8" ], date: date - 1)
      reward = row("reward", "staking", received: [ "ETH", "1" ], date: date, hour: 9)
      buy = row("buy", "buy", sent: [ "EUR", "8" ], received: [ "ETH", "1" ], date: date, hour: 10)
      sale = row("sale", "sell", sent: [ "ETH", "1" ], received: [ "EUR", "15" ], date: date)
      snapshot("15", "1")
      @provider_account.update!(current_balance: 20)
      store([ funding, buy, sale ])
      assert_empty process
      entry("buy").update!(name: "My purchase", user_modified: true)
      original = entry("buy").attributes

      store([ funding, reward, buy, sale ])
      2.times do
        result = BitvavoAccount::Processor.new(@provider_account.reload).process
        assert result[:success], result.inspect
      end
      assert_equal original, entry("buy").attributes
      assert_empty metadata["history_mismatches"]
      Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
      assert_equal gain, entry("sale").entryable.realized_gain_loss.value.amount
      assert_equal %w[bitvavo_reward bitvavo_buy bitvavo_sale], entries.trades.chronological.pluck(:external_id)
    end
  end

  test "multiple coin credits fit between two existing same-day trades" do
    buy, sale = book_trades_with_gap(microseconds: 3)
    store([ buy, row("reward", "fixed_staking", received: [ "ETH", "1" ], hour: 9),
      row("bonus", "distribution", received: [ "ETH", "1" ], hour: 10), sale ])
    2.times { assert_empty process }
    assert_equal %w[bitvavo_buy bitvavo_reward bitvavo_bonus bitvavo_sale], entries.trades.chronological.pluck(:external_id)
    assert_equal 4, entries.trades.distinct.count(:created_at)
  end

  test "a backfill with no room between trade timestamps reports the row and preserves existing entries" do
    buy, sale = book_trades_with_gap(microseconds: 1)
    original = entries.order(:created_at).map(&:attributes)
    store([ buy, row("reward", "staking", received: [ "ETH", "1" ], hour: 9), sale ])
    failure = process.sole
    assert_equal "reward", failure[:transaction_id]
    assert_equal "BitvavoAccount::ActivityProcessor::TradeOrderError", failure[:error_class]
    assert_equal original, entries.order(:created_at).map(&:attributes)
  end

  test "positive fees on staking rewards are diagnosed without posting cash or coins" do
    store([
      row("cash-fee", "fixed_staking", received: [ "ETH", "1" ], fees: [ "EUR", "0.1" ]),
      row("coin-fee", "staking", received: [ "ETH", "1" ], fees: [ "ETH", "0.1" ]),
      row("zero-fee", "staking", received: [ "ETH", "1" ], fees: [ "EUR", "0" ])
    ])
    2.times { assert_empty process }
    assert_equal [ "bitvavo_zero-fee" ], entries.pluck(:external_id)
    assert_equal({ "staking" => 1, "fixed_staking" => 1 }, metadata["unposted"])
    assert_equal [ I18n.t("bitvavo_items.bitvavo_item.unposted_warning", count: 2) ], @provider_account.warning_messages
    logs = DebugLogEntry.where(account_provider: @provider_account.account_provider, message: "Unposted Bitvavo activity")
    assert_equal %w[fixed_staking staking], logs.map { |log| log.metadata.fetch("type") }.sort
  end

  test "a reward sold in full can still fall back to the Bitvavo ticker" do
    provider = mock
    provider.stubs(:balance).returns([ { "symbol" => "EUR", "available" => "7", "inOrder" => "0" } ])
    provider.stubs(:staking_balance).returns([])
    provider.stubs(:ticker_prices).returns([ { "market" => "ETH-EUR", "price" => "15" } ])
    stub_history(provider, [
      row("sale", "sell", sent: [ "ETH", "1" ], received: [ "EUR", "7" ], date: @date + 1),
      row("reward", "staking", received: [ "ETH", "1" ])
    ])
    BitvavoItem::Importer.new(@item, bitvavo_provider: provider).import
    @provider_account.reload
    assert_empty process
    assert_empty @provider_account.raw_payload["assets"]
    assert_equal 7, @provider_account.current_balance
    assert_equal [ "Dividend", 1, 15, 0, 0, "EUR" ], trade_entry("reward")
    assert entry("reward").entryable.extra.dig("bitvavo", "price_missing")
  end

  test "rebates and bonuses reconcile as plain cash alongside purchases and both kinds of staking" do
    @security.prices.create!(date: @date, currency: "EUR", price: 18)
    history = [
      row("fund", "deposit", received: [ "EUR", "40" ]),
      row("buy", "buy", sent: [ "EUR", "16" ], received: [ "ETH", "1" ], price: "16", fees: [ "EUR", "0.05" ]),
      row("flex", "staking", received: [ "ETH", "0.03" ]),
      row("fixed", "fixed_staking", received: [ "ETH", "0.02" ]),
      row("refund", "rebate", received: [ "EUR", "0.05" ]),
      row("bonus", "campaign_new_user_incentive", received: [ "EUR", "3" ])
    ]
    snapshot("27", "1.05")
    store(history)
    2.times { assert_empty process }

    assert_equal history.size, entries.count
    assert_equal 27, -entries.sum(:amount)
    assert_equal BigDecimal("1.05"), total_trade_quantity
    assert_equal [ "standard", nil, BigDecimal("-0.05") ], cash_entry("refund")
    assert_equal [ "standard", nil, -3 ], cash_entry("bonus")
    assert_equal "campaign_new_user_incentive", entry("bonus").entryable.extra.dig("bitvavo", "type")
    assert_equal [ "campaign_new_user_incentive" ], metadata["unknown_types"]
    assert_empty metadata["history_mismatches"]
    assert_empty metadata["unposted"]
    totals = InvestmentStatement::Totals.new(@item.family, account_ids: [ @account.id ], date_range: @date..@date).call
    assert_equal [ 40, 0, 0 ], totals.values_at(:contributions, :dividends, :interest)
  end

  test "other one-sided cash credits keep EUR in a non-EUR family" do
    @item.family.update!(currency: "USD")
    types = %w[affiliate distribution new_bonus]
    snapshot("6", "0")
    store(types.map { |type| row(type, type, received: [ "EUR", "2" ]) })
    assert_empty process
    types.each do |type|
      assert_equal [ "standard", nil, -2 ], cash_entry(type)
      assert_equal "EUR", entry(type).currency
    end
    assert_equal [ "new_bonus" ], metadata["unknown_types"]
    assert_empty metadata["unposted"]
  end

  test "coin credits add priced dividend lots and diagnose each unfamiliar type only once" do
    @security.prices.create!(date: Date.yesterday, currency: "EUR", price: 12)
    types = %w[rebate affiliate distribution campaign_example new_bonus]
    credits = types.map { |type| row(type, type, received: [ "ETH", "1" ], date: Date.yesterday) }
    @provider_account.update!(extra: { "bitvavo" => { "unposted" => types.index_with(1) } })
    assert_equal [ I18n.t("bitvavo_items.bitvavo_item.unposted_warning", count: types.size) ], @provider_account.warning_messages
    snapshot("0", "5")
    store(credits)
    assert_empty process
    assert_empty metadata["unposted"]
    assert_empty @provider_account.warning_messages
    assert_equal %w[campaign_example new_bonus], metadata["unknown_types"].sort

    snapshot("0", "6")
    @provider_account.update!(current_balance: 30)
    store(credits + [ row("more", "new_bonus", received: [ "ETH", "1" ], date: Date.yesterday) ])
    result = BitvavoAccount::Processor.new(@provider_account).process
    assert result[:success], result.inspect
    assert_equal 6, entries.count
    assert_empty metadata["history_mismatches"]
    logs = DebugLogEntry.where(account_provider: @provider_account.account_provider, provider_key: "bitvavo",
      message: "Booked unfamiliar Bitvavo activity by shape")
    assert_equal %w[campaign_example new_bonus], logs.map { |log| log.metadata.fetch("type") }.sort
    types.each do |type|
      assert_equal [ "Dividend", 1, 12, 0, 0, "EUR" ], trade_entry(type)
      assert_equal type, entry(type).entryable.extra.dig("bitvavo", "type")
    end
    Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
    assert_equal 12, HoldingLot.find_by!(source_entry_id: entry("distribution").id).unit_cost
  end

  test "unpriced coin credits are dividends even at a zero fallback price" do
    store([ row("bonus", "distribution", received: [ "ETH", "2" ]) ])
    assert_empty process
    assert_equal [ "Dividend", 2, 0, 0, 0, "EUR" ], trade_entry("bonus")
    assert entry("bonus").entryable.extra.dig("bitvavo", "price_missing")
  end

  test "a backfilled conversion sells and buys before a same-day sale with one EUR fee" do
    date = Date.yesterday
    funding = row("cash", "deposit", received: [ "EUR", "20" ], date: date - 2)
    buy = row("buy", "buy", sent: [ "EUR", "15" ], received: [ "ETH", "3" ], date: date - 1)
    conversion = row("swap", "convert_sell", sent: [ "ETH", "2" ], received: [ "USDC", "16" ],
      price: "8", fees: [ "EUR", "0.25" ], date: date, hour: 10)
    sale = row("sale", "sell", sent: [ "USDC", "4" ], received: [ "EUR", "6" ], date: date)
    store([ funding, buy, sale ])
    assert_empty process
    original = entry("sale").attributes

    provider = mock
    provider.stubs(:balance).returns([ [ "EUR", "10.75" ], [ "ETH", "1" ], [ "USDC", "12" ] ].map do |symbol, qty|
      { "symbol" => symbol, "available" => qty, "inOrder" => "0" }
    end)
    provider.stubs(:staking_balance).returns([])
    provider.stubs(:ticker_prices).returns([ { "market" => "ETH-EUR", "price" => "10" }, { "market" => "USDC-EUR", "price" => "1" } ])
    stub_history(provider, [ sale, conversion, buy, funding ])
    @item.stubs(:bitvavo_provider).returns(provider)
    Security.any_instance.expects(:import_provider_prices).never
    2.times do
      @item.import_latest_bitvavo_data
      result = BitvavoAccount::Processor.new(@provider_account.reload).process
      assert result[:success], result.inspect
      assert_empty metadata["unposted"]
      assert_empty metadata["history_mismatches"]
    end
    assert_equal original, entry("sale").attributes
    assert_equal %w[bitvavo_buy bitvavo_swap_out bitvavo_swap_in bitvavo_sale], entries.trades.chronological.pluck(:external_id)
    assert_equal [ "Sell", -2, 8, BigDecimal("-15.75"), BigDecimal("0.25"), "EUR" ], trade_entry("swap_out")
    assert_equal [ "Buy", 16, 1, 16, 0, "EUR" ], trade_entry("swap_in")
    assert_equal "Sell 2 ETH", entry("swap_out").name
    assert_equal "Buy 16 USDC", entry("swap_in").name
    assert_equal BigDecimal("10.75"), -entries.sum(:amount)
    assert_equal BigDecimal("10.75"), @account.reload.cash_balance
    Balance::Materializer.new(@account, strategy: :reverse).materialize_balances
    assert_equal 1, @account.holdings.find_by!(security: @security, date: date).qty
    assert_equal 12, @account.holdings.find_by!(security: entry("swap_in").entryable.security, date: date).qty
    assert_equal [ 5, BigDecimal("10.75") ], @account.balances.where(date: (date - 1)..date).order(:date).pluck(:end_cash_balance)
    assert_equal BigDecimal("5.75"), entry("swap_out").entryable.realized_gain_loss.value.amount
    assert_equal 1, HoldingLot.find_by!(source_entry_id: entry("swap_in").id).unit_cost
    assert_equal 2, entry("sale").entryable.realized_gain_loss.value.amount
  end

  test "an unfamiliar conversion uses the sent coin's daily value and restores either missing leg without repricing" do
    quote = @security.prices.create!(date: @date, currency: "EUR", price: 5)
    store([ row("swap", "new_swap", sent: [ "ETH", "2.000012" ], received: [ "SOL", "3" ], price: "77", fees: [ "EUR", "0.01104" ]) ])
    assert_empty process
    assert_equal [ "new_swap" ], metadata["unknown_types"]
    assert_equal BigDecimal("10.0001"), entry("swap_in").amount
    assert_equal BigDecimal("0.011"), entries.sum(:amount)
    quote.update!(price: 20)
    %w[swap_out swap_in].each do |id|
      entry(id).destroy!
      assert_empty process
      assert_empty metadata["unposted"]
      assert_equal BigDecimal("10.0001"), entry("swap_in").amount
      assert_equal BigDecimal("0.011"), entry("swap_out").entryable.fee
      assert_equal BigDecimal("0.011"), entries.sum(:amount)
      assert_operator entry("swap_out").created_at, :<, entry("swap_in").created_at
    end
  end

  test "a purchase cannot stand in for a conversion leg with the same external id" do
    purchase = row("abc_in", "buy", sent: [ "EUR", "100" ], received: [ "SOL", "2" ], hour: 15)
    conversion = row("abc", "convert_sell", sent: [ "ETH", "2" ], received: [ "USDC", "8" ], price: "4")
    store([ purchase ])
    assert_empty process
    original = entry("abc_in").attributes

    # A shorter history window may no longer include the original purchase.
    store([ conversion ])
    failure = process.sole
    assert_equal "abc", failure[:transaction_id]
    assert_equal "BitvavoAccount::ActivityProcessor::ExternalIdConflict", failure[:error_class]
    assert_equal original, entries.sole.attributes
  end

  test "a conversion cannot claim a purchase id in the same import or hide a later collision" do
    purchase = row("abc_out", "buy", sent: [ "EUR", "100" ], received: [ "SOL", "2" ], hour: 15)
    conversion = row("abc", "convert_sell", sent: [ "ETH", "2" ], received: [ "USDC", "8" ], price: "4")
    store([ conversion, purchase ])
    2.times do
      assert_equal "abc", process.sole[:transaction_id]
      assert_equal "bitvavo_abc_out", entries.sole.external_id
      assert_equal 100, entries.sole.amount
    end
  end

  test "a later ordinary purchase cannot reuse the id of a booked conversion leg" do
    conversion = row("abc", "convert_sell", sent: [ "ETH", "2" ], received: [ "USDC", "8" ], price: "4")
    store([ conversion ])
    assert_empty process
    store([ conversion, row("abc_in", "buy", sent: [ "EUR", "100" ], received: [ "SOL", "2" ]) ])
    assert_equal "abc_in", process.sole[:transaction_id]
    assert_equal 2, entries.count
    assert_equal 8, entry("abc_in").amount
  end

  test "either leg can be restored when the principal rounds to zero" do
    quote = @security.prices.create!(date: @date, currency: "EUR", price: 4000)
    store([ row("tiny", "sell", sent: [ "ETH", "0.00000001" ], received: [ "USDC", "0.00004" ],
      fees: [ "USDC", "0.000001" ]) ])
    assert_empty process
    quote.update!(price: 5000)
    %w[tiny_out tiny_in].each do |id|
      entry(id).destroy!
      assert_empty process
      assert_empty metadata["unposted"]
      assert_equal [ "Sell", BigDecimal("-0.00000001"), 4000, 0, 0, "EUR" ], trade_entry("tiny_out")
      assert_equal [ "Buy", BigDecimal("0.000039"), 1, 0, 0, "EUR" ], trade_entry("tiny_in")
    end
  end

  test "restoring a conversion keeps the original unit prices when cash rounded up" do
    store([ row("small", "sell", sent: [ "ETH", "0.00000001" ], received: [ "USDC", "0.00006" ], price: "6000") ])
    assert_empty process
    %w[small_in small_out].each do |id|
      entry(id).destroy!
      assert_empty process
      assert_equal 1, entry("small_in").entryable.price
      assert_equal 6000, entry("small_out").entryable.price
      assert_equal BigDecimal("0.0001"), entry("small_in").amount
      assert_equal 0, entries.sum(:amount)
    end
  end

  test "a conversion awaiting a daily price warns even when the replay matches the snapshot" do
    @provider_account.update!(raw_payload: { "cash_eur" => "0", "assets" => [ { "symbol" => "USDC", "total" => "30" } ] })
    store([
      row("funding", "deposit", received: [ "ETH", "2" ]),
      row("swap", "sell", sent: [ "ETH", "2" ], received: [ "USDC", "30" ])
    ])

    assert_empty process
    assert_empty metadata["history_mismatches"]
    assert_equal [ "bitvavo_funding" ], entries.pluck(:external_id)
    assert_equal [ I18n.t("bitvavo_items.bitvavo_item.unposted_warning", count: 1) ], @provider_account.warning_messages

    @security.prices.create!(date: @date, currency: "EUR", price: 15)
    assert_empty process
    assert_empty metadata["unposted"]
    assert_empty @provider_account.warning_messages
    assert_equal %w[bitvavo_funding bitvavo_swap_in bitvavo_swap_out], entries.pluck(:external_id).sort
  end

  test "repeated fills share daily quotes and FX including misses only within a sync" do
    store(10.times.map do |i|
      row("swap#{i}", "sell", sent: [ "ETH", (i + 1).to_s ], received: [ "USDC", "30" ])
    end)
    logs = DebugLogEntry.where(family: @item.family, provider_key: "bitvavo")
    assert_queries_match(/FROM "security_prices"/, count: 1) { assert_empty process }
    assert_equal 10, logs.where(message: "Missing Bitvavo conversion value").sole.metadata["count"]

    @security.prices.create!(date: @date, currency: "USD", price: 20)
    ExchangeRate.expects(:find_or_fetch_rate).with(from: "USD", to: "EUR", date: @date).returns(nil, OpenStruct.new(rate: BigDecimal("0.6"))).twice
    assert_queries_match(/FROM "security_prices"/, count: 1) { assert_empty process }
    assert_equal 1, logs.where(message: "Missing Bitvavo activity exchange rate").count
    assert_equal({ "sell" => 10 }, metadata["unposted"])
    assert_empty entries

    assert_empty process
    assert_empty metadata["unposted"]
    assert_equal 20, entries.count
    assert_equal 12, entry("swap0_in").amount
    assert_equal 120, entry("swap9_in").amount
  end

  test "USDC quotes use dated sent-coin prices and FX, retrying both legs together" do
    @item.family.update!(currency: "USD")
    swap = row("swap", "sell", sent: [ "ETH", "2" ], received: [ "USDC", "30" ], price: "15")
      .merge("priceCurrency" => "USDC", "address" => "private")
    store([ swap ])
    snapshot("0", "1")
    quote = @security.prices.create!(date: @date, currency: "USD", price: 20, provisional: true)
    Security.any_instance.expects(:import_provider_prices).with(start_date: @date, end_date: @date).times(3)
    assert_empty process
    assert_empty entries
    assert_equal({ "sell" => 1 }, metadata["unposted"])
    quote.update!(provisional: false)
    ExchangeRate.expects(:find_or_fetch_rate).with(from: "USD", to: "EUR", date: @date).returns(nil, OpenStruct.new(rate: BigDecimal("0.6"))).twice
    assert_empty process
    assert_empty entries
    assert_empty process
    assert_empty metadata["unposted"]
    assert_equal [ "Sell", -2, 12, -24, 0, "EUR" ], trade_entry("swap_out")
    assert_equal [ "Buy", 30, BigDecimal("0.8"), 24, 0, "EUR" ], trade_entry("swap_in")
    assert_equal 0, entries.sum(:amount)
    entries.each do |e|
      extra = e.entryable.extra.fetch("bitvavo")
      assert_equal %w[swap USDC 15], extra.values_at("transaction_id", "price_currency", "price_amount")
      refute extra.key?("address")
    end
    entry("swap_in").update!(name: "My purchase", user_modified: true)
    original = entries.order(:external_id).map { |e| [ e.attributes, e.entryable.attributes ] }
    quote.update!(price: 50)
    assert_empty process
    assert_equal original, entries.order(:external_id).map { |e| [ e.attributes, e.entryable.attributes ] }
  end

  test "native fees reduce only the paying leg and preserve the gross EUR value for lots and proceeds" do
    store([
      row("a", "convert_buy", sent: [ "USDC", "10" ], received: [ "ETH", "2" ], price: "4", fees: [ "USDC", "0.1" ]),
      row("b", "convert_sell", sent: [ "ETH", "1" ], received: [ "USDC", "5" ], price: "4", fees: [ "USDC", "0.1" ])
    ])
    2.times { assert_empty process }
    assert_equal 4, entries.count
    assert_equal [ "Sell", BigDecimal("-10.1"), BigDecimal("0.8"), -8, BigDecimal("0.08"), "EUR" ], trade_entry("a_out")
    assert_equal [ "Buy", 2, 4, 8, 0, "EUR" ], trade_entry("a_in")
    assert_equal [ "Sell", -1, 4, -4, 0, "EUR" ], trade_entry("b_out")
    assert_equal [ "Buy", BigDecimal("4.9"), BigDecimal("0.8"), 4, BigDecimal("0.08"), "EUR" ], trade_entry("b_in")
    assert_equal 0, entries.sum(:amount)
  end

  test "a failed acquisition rolls back its sale and a third-coin fee stays unposted" do
    store([
      row("bad", "convert_buy", sent: [ "SOL", "2" ], received: [ "ETH", "1" ], price: "4", fees: [ "ETH", "1" ]),
      row("third", "buy", sent: [ "SOL", "2" ], received: [ "ETH", "1" ], price: "4", fees: [ "BTC", "0.1" ]),
      row("later", "deposit", received: [ "EUR", "2" ])
    ])
    assert_equal "bad", process.sole[:transaction_id]
    assert_equal [ "bitvavo_later" ], entries.pluck(:external_id)
    assert_equal({ "buy" => 1 }, metadata["unposted"])
  end

  test "EUR-routed convert rows keep their own ids and net to just the explicit fee" do
    store([
      row("from", "convert_sell", sent: [ "ETH", "2" ], received: [ "EUR", "12" ], price: "6"),
      row("to", "convert_buy", sent: [ "EUR", "12" ], received: [ "SOL", "3" ], price: "4", fees: [ "EUR", "0.12" ])
    ])
    2.times { assert_empty process }
    assert_equal [ "Sell", -2, 6, -12, 0, "EUR" ], trade_entry("from")
    assert_equal [ "Buy", 3, 4, BigDecimal("12.12"), BigDecimal("0.12"), "EUR" ], trade_entry("to")
    assert_equal BigDecimal("0.12"), entries.sum(:amount)
  end

  test "counts never-posted and unexpected shapes and records only changing diagnostics" do
    activity = %w[margin_loan_borrow internal_transfer withdrawal convert_buy].map do |type|
      row(type, type, received: [ "ETH", "1" ])
    end
    activity << row("unknown", "surprise", sent: [ "ETH", "1" ])
    activity << row("same", "convert_sell", sent: [ "SOL", "1" ], received: [ "SOL", "4" ])
    activity << row("third-fee", "buy", sent: [ "EUR", "1" ], received: [ "ETH", "1" ], fees: [ "BTC", "0.001" ])
    activity << row("posted", "new_swap", sent: [ "EUR", "5" ], received: [ "ETH", "1" ])
    store(activity)
    2.times { assert_empty process }
    assert_equal [ "bitvavo_posted" ], entries.pluck(:external_id)
    assert_equal activity.excluding(activity.last).to_h { |r| [ r["type"], 1 ] }, metadata["unposted"]
    logs = DebugLogEntry.where(family: @item.family, provider_key: "bitvavo")
    assert_equal 1, logs.where(message: "Booked unfamiliar Bitvavo activity by shape").count
    assert_equal 1, logs.where(message: "Bitvavo history differs from balance snapshot").count
    assert_includes metadata["history_mismatches"], { "asset" => "SOL", "difference" => "3.0" }
    assert logs.where(message: "Unposted Bitvavo activity").any? { |log| log.metadata["type"] == "surprise" }
    store([])
    assert_empty process
    assert_empty metadata["unposted"]
    assert_empty metadata["history_mismatches"]
  end

  test "one invalid row fails processing without blocking later rows or logging private payload fields" do
    bad = row("bad", "deposit", received: [ "EUR", "not-a-number" ]).merge("address" => "private-reference")
    no_type = row("missing-type", "deposit", received: [ "EUR", "1" ]).except("type")
    store([ bad, no_type, row("ok", "deposit", received: [ "EUR", "1" ]).merge("address" => "private-reference") ])
    result = BitvavoAccount::Processor.new(@provider_account).process
    refute result[:success]
    assert_equal %w[bad missing-type], result[:failures].pluck(:transaction_id)
    assert_equal(-1, entry("ok").amount)
    refute_includes entry("ok").entryable.extra.to_s, "private-reference"
    log = DebugLogEntry.find_by!(family: @item.family, message: "Failed to process Bitvavo activity")
    refute_includes log.metadata.to_s, "private-reference"
    assert_equal @provider_account.account_provider, log.account_provider
  end

  test "selling the last coin zeroes its holding while keeping trades and moves the anchor before them" do
    snapshot("0", "1")
    buy = row("buy", "buy", received: [ "ETH", "1" ], sent: [ "EUR", "5" ])
    deposit = row("fund", "deposit", received: [ "EUR", "5" ])
    store([ deposit, buy ])
    assert BitvavoAccount::Processor.new(@provider_account).process[:success]
    assert_equal 1, @account.holdings.order(date: :desc).first.qty
    snapshot("8", "0")
    store([ deposit, buy, row("sell", "sell", sent: [ "ETH", "1" ], received: [ "EUR", "8" ]) ])
    assert BitvavoAccount::Processor.new(@provider_account).process[:success]
    assert_equal 0, @account.holdings.where(date: Date.current).sole.qty
    assert_equal 2, entries.where(entryable_type: "Trade").count
    assert_operator @account.entries.where(entryable_type: "Valuation").minimum(:date), :<, @date
  end

  test "new sales follow the same security remap as existing purchases" do
    snapshot("0", "1")
    buy = row("buy", "buy", sent: [ "EUR", "5" ], received: [ "ETH", "1" ])
    store([ buy ])
    assert BitvavoAccount::Processor.new(@provider_account).process[:success]
    other = BitvavoAccount::SecurityResolver.resolve("OTHER")
    @account.holdings.sole.remap_security!(other)

    snapshot("8", "0")
    store([ buy, row("sale", "sell", sent: [ "ETH", "1" ], received: [ "EUR", "8" ]) ])
    assert BitvavoAccount::Processor.new(@provider_account).process[:success]
    assert_equal other, @account.holdings.sole.security
    assert_equal other, entry("buy").entryable.security
    assert_equal other, entry("sale").entryable.security
  end

  test "acquisition cost includes a fee paid in the coin" do
    snapshot("0", "1.9")
    store([ row("buy", "buy", sent: [ "EUR", "10" ], received: [ "ETH", "2" ],
      fees: [ "ETH", "0.1" ], date: Date.yesterday) ])
    @provider_account.update!(current_balance: 9.5)
    assert BitvavoAccount::Processor.new(@provider_account).process[:success]
    Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
    lot = HoldingLot.find_by!(source_entry_id: entry("buy").id)
    assert_equal BigDecimal("1.9"), lot.qty
    assert_equal entry("buy").amount, (lot.unit_cost * lot.qty).round(2)
  end

  test "a provisional quote can later be corrected" do
    snapshot("0", "2")
    store([ row("dep", "deposit", received: [ "ETH", "1" ]),
      row("second", "deposit", received: [ "ETH", "1" ], date: @date + 1) ])
    @security.prices.create!(date: @date + 1, currency: "EUR", price: 6, carried_forward: true)
    assert_empty process
    assert_equal 5, entry("second").entryable.price
    assert entry("second").entryable.extra.dig("bitvavo", "price_missing")

    quote = @security.prices.create!(date: @date, currency: "EUR", price: 7, carried_forward: true, provisional: true)
    assert_empty process
    assert entry("dep").entryable.extra.dig("bitvavo", "price_missing")
    quote.update!(price: 9, carried_forward: false, provisional: false)
    assert_empty process
    assert_equal 9, entry("dep").entryable.price
    refute entry("dep").entryable.extra.fetch("bitvavo").key?("price_missing")
  end

  test "ticker price remains available for a fully withdrawn asset" do
    provider = mock
    provider.stubs(:balance).returns([])
    provider.stubs(:staking_balance).returns([])
    provider.stubs(:ticker_prices).returns([ { "market" => "ETH-EUR", "price" => "2000" } ])
    stub_history(provider, [
      row("dep", "deposit", received: [ "ETH", "1" ]),
      row("out", "withdrawal", sent: [ "ETH", "1" ], date: @date + 1)
    ])
    BitvavoItem::Importer.new(@item, bitvavo_provider: provider).import
    @provider_account.reload
    assert_empty process
    assert_empty @provider_account.raw_payload["assets"]
    assert_equal 2000, entry("out").entryable.price
    assert entry("out").entryable.extra.dig("bitvavo", "price_missing")
  end

  test "malformed type does not disclose nested private data" do
    store([ row("bad", { "address" => "private-value" }, received: [ "EUR", "1" ]) ])
    failures = process
    refute_empty failures
    log = DebugLogEntry.find_by!(family: @item.family, message: "Failed to process Bitvavo activity")
    refute_includes log.metadata.to_s, "private-value"
    refute_includes failures.to_s, "private-value"
  end

  test "excluded margin rows do not prevent balance sync" do
    store([
      row("margin", "margin_loan_interest", sent: [ "ETH", "1" ]).merge("feesAmount" => "0"),
      { "transactionId" => "loan", "type" => "loan" },
      row("cash", "deposit", received: [ "EUR", "1" ])
    ])
    result = BitvavoAccount::Processor.new(@provider_account).process
    assert result[:success], result.inspect
    assert_equal({ "margin_loan_interest" => 1, "loan" => 1 }, metadata["unposted"])
    assert_empty @provider_account.warning_messages
    assert_equal [ "bitvavo_cash" ], entries.pluck(:external_id)
    assert_includes metadata["history_mismatches"], { "asset" => "ETH", "difference" => "-1.0" }
  end

  test "missing FX is diagnosed on booking and on later attempts to recover the price" do
    @security.prices.create!(date: @date, currency: "USD", price: 7)
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    snapshot("0", "1")
    store([ row("dep", "deposit", received: [ "ETH", "1" ]) ])
    logs = DebugLogEntry.where(family: @item.family, account_provider: @provider_account.account_provider,
      provider_key: "bitvavo", message: "Missing Bitvavo activity exchange rate")
    2.times do
      assert_difference -> { logs.count }, 1 do
        assert_empty process
      end
      assert_equal 5, entry("dep").entryable.price
      assert entry("dep").entryable.extra.dig("bitvavo", "price_missing")
    end
    assert_equal [ "USD", "EUR", @date.iso8601 ], logs.first.metadata.values_at("from_currency", "to_currency", "date")
    refute DebugLogEntry.exists?(family: @item.family, message: "Missing historical Bitvavo activity price")
  end

  test "missing spot FX leaves a flagged zero price and records the ticker conversion date" do
    @item.family.update!(currency: "USD")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    snapshot("0", "1")
    store([ row("dep", "deposit", received: [ "ETH", "1" ]) ])
    assert_empty process
    assert_equal 0, entry("dep").entryable.price
    assert entry("dep").entryable.extra.dig("bitvavo", "price_missing")
    log = DebugLogEntry.find_by!(family: @item.family, message: "Missing Bitvavo activity exchange rate")
    assert_equal [ "EUR", "USD", Date.current.iso8601 ], log.metadata.values_at("from_currency", "to_currency", "date")
  end

  test "a sale with a coin fee has the same proceeds in the cash ledger and realized gain calculation" do
    snapshot("10", "0")
    store([
      row("buy", "buy", sent: [ "EUR", "4.2" ], received: [ "ETH", "2.1" ], date: 2.days.ago.to_date),
      row("sale", "sell", sent: [ "ETH", "2" ], received: [ "EUR", "10" ], price: "5",
        fees: [ "ETH", "0.1" ], date: Date.yesterday)
    ])
    @provider_account.update!(current_balance: 10)
    assert BitvavoAccount::Processor.new(@provider_account).process[:success]
    Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
    sale = entry("sale")
    assert_equal BigDecimal("-2.1"), sale.entryable.qty
    assert_equal(-10, sale.amount)
    assert_equal 10, sale.entryable.realized_gain_loss.current.amount
    assert_equal "0.1", sale.entryable.extra.dig("bitvavo", "fees_amount")
  end

  private
    def book_trades_with_gap(microseconds:)
      buy = row("buy", "buy", sent: [ "EUR", "8" ], received: [ "ETH", "1" ], hour: 8)
      sale = row("sale", "sell", sent: [ "ETH", "1" ], received: [ "EUR", "15" ])
      store([ buy, sale ])
      assert_empty process
      entry("sale").update_columns(created_at: entry("buy").created_at + Rational(microseconds, 1_000_000))
      [ buy, sale ]
    end

    def total_trade_quantity
      Trade.where(id: entries.trades.select(:entryable_id)).sum(:qty)
    end

    def stub_history(provider, history)
      provider.stubs(:account_history).returns({ "currentPage" => 1, "totalPages" => 1, "maxItems" => 100, "items" => history })
    end

    def sync_stake(provider, available, locked, history)
      provider.stubs(:balance).returns([
        { "symbol" => "ETH", "available" => available, "inOrder" => "0" },
        { "symbol" => "EUR", "available" => "10", "inOrder" => "0" }
      ])
      provider.stubs(:staking_balance).returns(locked)
      stub_history(provider, history)
      @item.import_latest_bitvavo_data
      result = BitvavoAccount::Processor.new(@provider_account.reload).process
      assert result[:success], result.inspect
      assert_empty metadata["history_mismatches"]
      assert_empty metadata["unposted"]
    end

    def snapshot(cash, qty)
      assets = if qty == "0"
        []
      else
        [ { "symbol" => "ETH", "total" => qty, "price_eur" => "5", "value_eur" => (qty.to_d * 5).to_s("F"),
            "price_source" => "bitvavo_ticker", "price_status" => "exact" } ]
      end
      @provider_account.update!(raw_payload: { "cash_eur" => cash, "assets" => assets })
    end

    def row(id, type, received: nil, sent: nil, fees: nil, price: nil, date: @date, hour: 12)
      result = { "transactionId" => id, "type" => type, "executedAt" => date.in_time_zone.change(hour: hour).iso8601(3) }
      { "received" => received, "sent" => sent, "fees" => fees, "price" => (price && [ "EUR", price ]) }.compact.each do |leg, (currency, amount)|
        result["#{leg}Currency"] = currency
        result["#{leg}Amount"] = amount
      end
      result
    end

    def store(rows)
      @provider_account.update!(raw_transactions_payload: { "history" => rows })
    end

    def process
      BitvavoAccount::ActivityProcessor.new(@provider_account).process
    end

    def metadata
      @provider_account.reload.extra.fetch("bitvavo")
    end

    def entries
      @account.entries.where(source: "bitvavo")
    end

    def entry(id)
      entries.find_by!(external_id: "bitvavo_#{id}")
    end

    def trade_entry(id)
      e = entry(id)
      t = e.entryable
      [ t.investment_activity_label, t.qty, t.price, e.amount, t.fee, e.currency ]
    end

    def cash_entry(id)
      e = entry(id)
      [ e.entryable.kind, e.entryable.investment_activity_label, e.amount ]
    end
end
