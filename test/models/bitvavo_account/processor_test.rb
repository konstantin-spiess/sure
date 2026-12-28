# frozen_string_literal: true

require "test_helper"

class BitvavoAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "EUR")
    @item = BitvavoItem.create!(family: @family, name: "Bitvavo", api_key: "k", api_secret: "s")
    @bitvavo_account = @item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 2050,
      raw_payload: { "cash_eur" => "50.0", "assets" => [] }
    )
    @account = Account.create_from_bitvavo_account(@bitvavo_account)
    @bitvavo_account.ensure_account_provider!(@account)
    BitvavoAccount::HoldingsProcessor.any_instance.stubs(:process).returns(success: true, failures: [])
  end

  test "does nothing until the account is linked" do
    @bitvavo_account.account_provider.destroy!

    assert_nil BitvavoAccount::Processor.new(@bitvavo_account.reload).process
  end

  test "sets the balance, cash and currency" do
    result = BitvavoAccount::Processor.new(@bitvavo_account).process

    assert_equal true, result[:success]
    @account.reload
    assert_equal BigDecimal("2050"), @account.balance
    assert_equal BigDecimal("50"), @account.cash_balance
    assert_equal "EUR", @account.currency
    assert_equal false, @bitvavo_account.reload.extra.dig("bitvavo", "stale_rate")
  end

  test "converts to the family currency and records a stale rate" do
    @family.update!(currency: "USD")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current - 1.day, rate: 1.1)

    BitvavoAccount::Processor.new(@bitvavo_account).process

    @account.reload
    assert_equal BigDecimal("2255"), @account.balance
    assert_equal BigDecimal("55"), @account.cash_balance
    assert_equal "USD", @account.currency
    assert_equal({
      "stale_rate" => true,
      "rate_date_used" => (Date.current - 1.day).to_s,
      "rate_target_date" => Date.current.to_s
    }, @bitvavo_account.reload.extra["bitvavo"].slice("stale_rate", "rate_date_used", "rate_target_date"))
  end

  test "leaves the balance alone without a rate" do
    @family.update!(currency: "USD")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    balance_before = @account.reload.balance

    assert_raises(BitvavoAccount::EurConverter::ConversionUnavailableError) do
      BitvavoAccount::Processor.new(@bitvavo_account).process
    end
    assert_equal balance_before, @account.reload.balance
  end

  test "leaves the balance alone when the snapshot is unknown" do
    @bitvavo_account.update!(raw_payload: { "status" => "error" })
    balance_before = @account.reload.balance

    assert_raises(BitvavoAccount::Processor::SnapshotUnavailableError) do
      BitvavoAccount::Processor.new(@bitvavo_account).process
    end
    assert_equal balance_before, @account.reload.balance
  end

  test "rejects incomplete cash or total before replacing any positions" do
    BitvavoAccount::HoldingsProcessor.any_instance.expects(:process).never
    before = @account.reload.attributes.slice("balance", "cash_balance")
    [ { "assets" => [] }, { "assets" => [], "cash_eur" => "NaN" } ].each do |payload|
      @bitvavo_account.update!(raw_payload: payload)
      assert_raises(BitvavoAccount::Processor::SnapshotUnavailableError) do
        BitvavoAccount::Processor.new(@bitvavo_account).process
      end
    end
    @bitvavo_account.update!(current_balance: nil, raw_payload: { "assets" => [], "cash_eur" => "0" })
    assert_raises(BitvavoAccount::Processor::SnapshotUnavailableError) do
      BitvavoAccount::Processor.new(@bitvavo_account).process
    end
    assert_equal before, @account.reload.attributes.slice(*before.keys)
  end

  test "reports holding failures" do
    BitvavoAccount::HoldingsProcessor.any_instance.stubs(:process).returns(
      success: false, failures: [ { kind: "holding", symbol: "ETH", error: "boom" } ]
    )

    result = BitvavoAccount::Processor.new(@bitvavo_account).process

    assert_equal false, result[:success]
    assert_equal "ETH", result[:failures].first[:symbol]
  end
end
