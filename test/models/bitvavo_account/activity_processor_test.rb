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
    assert_equal BigDecimal("0.9"), Trade.where(id: entries.where(entryable_type: "Trade").select(:entryable_id)).sum(:qty)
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

  test "counts never-posted, unexpected and deferred shapes and records only changing diagnostics" do
    activity = %w[margin_loan_borrow internal_transfer staking fixed_staking withdrawal_cancelled rebate campaign_example].map do |type|
      row(type, type, received: [ "ETH", "1" ])
    end
    activity << row("unknown", "surprise", sent: [ "ETH", "1" ])
    activity << row("swap", "convert_sell", sent: [ "ETH", "1" ], received: [ "SOL", "3" ])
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
    provider.stubs(:account_history).returns({
      "currentPage" => 1, "totalPages" => 1, "maxItems" => 100,
      "items" => [ row("dep", "deposit", received: [ "ETH", "1" ]),
        row("out", "withdrawal", sent: [ "ETH", "1" ], date: @date + 1) ]
    })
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
    def snapshot(cash, qty)
      assets = if qty == "0"
        []
      else
        [ { "symbol" => "ETH", "total" => qty, "price_eur" => "5", "value_eur" => (qty.to_d * 5).to_s("F"),
            "price_source" => "bitvavo_ticker", "price_status" => "exact" } ]
      end
      @provider_account.update!(raw_payload: { "cash_eur" => cash, "assets" => assets })
    end

    def row(id, type, received: nil, sent: nil, fees: nil, price: nil, date: @date)
      result = { "transactionId" => id, "type" => type, "executedAt" => date.in_time_zone.noon.iso8601(3) }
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
