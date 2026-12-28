# frozen_string_literal: true

require "test_helper"

class BitvavoItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = BitvavoItem.create!(family: @family, name: "Bitvavo", api_key: "k", api_secret: "s")
    @bitvavo_account = @item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000,
      raw_payload: { "cash_eur" => "0", "assets" => [] }
    )
    @sync = @item.syncs.create!
  end

  test "fails and asks for new credentials when none are configured" do
    @item.update_columns(api_key: "   ")
    @item.expects(:import_latest_bitvavo_data).never

    perform

    assert @item.reload.requires_update?
    assert @sync.reload.failed?
    assert_equal I18n.t("bitvavo_item.syncer.credentials_invalid"), @sync.error
    assert DebugLogEntry.exists?(family: @family, provider_key: "bitvavo", source: "BitvavoItem::Syncer")
  end

  test "a staking permission failure keeps the last snapshot and asks for a credential update" do
    @bitvavo_account.update!(raw_payload: { "cash_eur" => "0", "assets" => [], "staking_balance" => [] })
    previous = @bitvavo_account.raw_payload
    provider = mock
    provider.stubs(:balance).returns([])
    provider.stubs(:staking_balance).raises(Provider::Bitvavo::PermissionError.new("Denied", error_code: 311))
    @item.stubs(:bitvavo_provider).returns(provider)

    assert_raises(Provider::Bitvavo::PermissionError) { perform }
    assert @item.reload.requires_update?
    assert_equal I18n.t("bitvavo_item.syncer.errors.permission"), @sync.reload.error
    assert_equal previous, @bitvavo_account.reload.raw_payload
  end

  {
    Provider::Bitvavo::AuthenticationError => "authentication",
    Provider::Bitvavo::PermissionError => "permission",
    Provider::Bitvavo::IpNotAllowedError => "ip_not_allowed"
  }.each do |error_class, message_key|
    test "#{error_class.name.demodulize} asks for new credentials and fails the sync" do
      @item.expects(:import_latest_bitvavo_data).raises(error_class.new("Bitvavo API error", error_code: 300, http_status: 403))

      assert_raises(error_class) { perform }

      assert @item.reload.requires_update?
      assert @sync.reload.failed?
      assert_equal I18n.t("bitvavo_item.syncer.errors.#{message_key}"), @sync.error
    end
  end

  {
    Provider::Bitvavo::RateLimitError => "rate_limited",
    Provider::Bitvavo::ClockSkewError => "clock_skew",
    Provider::Bitvavo::ApiError => "api_error"
  }.each do |error_class, message_key|
    test "#{error_class.name.demodulize} fails the sync and keeps the connection's status" do
      @item.expects(:import_latest_bitvavo_data).raises(error_class.new("Bitvavo API error", error_code: 105, http_status: 429))
      DebugLogEntry.expects(:capture).with(has_entries(
        category: "provider_sync_error",
        level: "error",
        provider_key: "bitvavo",
        family: @family,
        metadata: has_entries(bitvavo_item_id: @item.id, error_class: error_class.name, error_code: 105)
      ))

      assert_raises(error_class) { perform }

      assert @item.reload.good?
      assert @sync.reload.failed?
      assert_equal I18n.t("bitvavo_item.syncer.errors.#{message_key}", code: 105), @sync.error
    end
  end

  test "the sync job keeps the IP remedy and captures the linked account" do
    link = link_account
    error = Provider::Bitvavo::IpNotAllowedError.new("Bitvavo API error 307", error_code: 307, http_status: 403)
    @item.stubs(:import_latest_bitvavo_data).raises(error)

    @sync.perform

    assert @sync.reload.failed?
    assert_equal I18n.t("bitvavo_item.syncer.errors.ip_not_allowed"), @sync.error
    entry = DebugLogEntry.find_by!(family: @family, provider_key: "bitvavo", source: "BitvavoItem::Syncer", account_provider: link)
    assert_equal 307, entry.metadata["error_code"]
  end

  test "an unavailable staking balance fails the sync with a localized message" do
    @item.expects(:import_latest_bitvavo_data).raises(BitvavoItem::Importer::StakingBalanceUnavailableError, "unavailable")

    assert_raises(BitvavoItem::Importer::StakingBalanceUnavailableError) { perform }

    assert_equal I18n.t("bitvavo_item.syncer.errors.staking_unavailable"), @sync.reload.error
  end

  test "a successful import restores a connection that needed an update" do
    @item.update!(status: :requires_update)
    @item.expects(:import_latest_bitvavo_data).returns(success: true)

    perform

    assert @item.reload.good?
  end

  test "an unlinked account marks the connection as pending setup and is not processed" do
    @item.expects(:import_latest_bitvavo_data).returns(success: true)
    @item.expects(:process_accounts).never

    perform

    assert @item.reload.pending_account_setup?
    assert_not @sync.reload.failed?
  end

  test "processes and schedules linked accounts" do
    link_account
    @item.update!(pending_account_setup: true)
    @item.expects(:import_latest_bitvavo_data).returns(success: true)
    @item.expects(:process_accounts).returns([ { bitvavo_account_id: @bitvavo_account.id, success: true } ])
    @item.expects(:schedule_account_syncs).returns([ { account_id: @account.id, success: true } ])

    perform

    assert_not @item.reload.pending_account_setup?
    assert_not @sync.reload.failed?
  end

  test "counts a newly imported trade even when its entry sorts before an older import" do
    link_account
    @item.stubs(:import_latest_bitvavo_data)
    @item.stubs(:process_accounts).returns([])
    @item.stubs(:schedule_account_syncs).returns([])
    trade = Trade.new(security: BitvavoAccount::SecurityResolver.resolve("ETH"), qty: 1, price: 12, currency: "EUR")
    @account.entries.create!(source: "bitvavo", external_id: "bitvavo_reward", date: Date.yesterday,
      created_at: 1.hour.ago, amount: 0, currency: "EUR", name: "Staking reward 1 ETH", entryable: trade)

    perform

    assert_equal 1, @sync.reload.sync_stats["trades_imported"]
  end

  test "a processing failure fails the sync before any balance sync is scheduled" do
    link_account
    @item.expects(:import_latest_bitvavo_data).returns(success: true)
    @item.expects(:process_accounts).returns([ { bitvavo_account_id: @bitvavo_account.id, success: false, error: "boom" } ])
    @item.expects(:schedule_account_syncs).never
    DebugLogEntry.expects(:capture).with(has_entries(
      level: "error",
      provider_key: "bitvavo",
      metadata: has_entries(bitvavo_item_id: @item.id)
    ))

    error = assert_raises(BitvavoItem::Syncer::ProcessingFailureError) { perform }

    assert_equal I18n.t("bitvavo_item.syncer.processing_failed", count: 1), error.message
    assert @sync.reload.failed?
    assert @item.reload.good?
  end

  test "a failure to schedule an account's balance sync fails the sync" do
    link_account
    @item.expects(:import_latest_bitvavo_data).returns(success: true)
    @item.expects(:process_accounts).returns([ { bitvavo_account_id: @bitvavo_account.id, success: true } ])
    @item.expects(:schedule_account_syncs).returns([ { account_id: @account.id, success: false, error: "boom" } ])

    assert_raises(BitvavoItem::Syncer::ProcessingFailureError) { perform }
    assert @sync.reload.failed?
  end

  test "process_accounts reports a processor's failures" do
    link_account
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(success: false, failures: [ { kind: "holding", error: "boom" } ])

    result = @item.process_accounts

    assert_equal false, result.first[:success]
    assert_equal "holding", result.first[:result][:failures].first[:kind]
  end

  test "process_accounts captures a processor that raises" do
    link_account
    BitvavoAccount::Processor.any_instance.stubs(:process).raises(StandardError, "private provider data")

    result = @item.process_accounts

    assert_equal [ false ], result.map { |entry| entry[:success] }
    log = DebugLogEntry.find_by!(family: @family, provider_key: "bitvavo", source: "BitvavoItem")
    assert_equal "StandardError", log.metadata["error_class"]
    refute_includes [ log.message, log.metadata, result ].to_s, "private provider data"
  end

  private

    def perform
      BitvavoItem::Syncer.new(@item).perform_sync(@sync)
    end

    def link_account
      @account = Account.create_from_bitvavo_account(@bitvavo_account)
      @bitvavo_account.ensure_account_provider!(@account)
    end
end
