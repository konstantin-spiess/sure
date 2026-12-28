# frozen_string_literal: true

require "test_helper"

class BitvavoItemTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @item = BitvavoItem.create!(family: @family, name: "My Bitvavo", api_key: "test_key", api_secret: "test_secret")
  end

  test "has good status by default" do
    assert_equal "good", @item.status
  end

  test "strips credential whitespace before validation" do
    item = BitvavoItem.create!(family: @family, name: "Whitespace Bitvavo", api_key: " key \n", api_secret: " secret \n")

    assert_equal "key", item.api_key
    assert_equal "secret", item.api_secret
  end

  test "rejects whitespace-only credentials" do
    item = BitvavoItem.new(family: @family, name: "Blank Bitvavo", api_key: "   ", api_secret: "\n")

    assert_not item.valid?
    assert_includes item.errors[:api_key], "can't be blank"
    assert_includes item.errors[:api_secret], "can't be blank"
  end

  test "a trimmed API key can be active only once per family" do
    duplicate = @item.dup
    duplicate.api_key = " #{@item.api_key} "
    assert_not duplicate.valid?
    assert duplicate.errors.of_kind?(:api_key, :taken)

    duplicate.family = families(:empty)
    duplicate.save!
    @item.update!(scheduled_for_deletion: true)
    duplicate.update!(family: @family)
  end

  test "the database rejects competing connections even if both pass validation" do
    duplicate = @item.dup
    assert_raises(ActiveRecord::RecordNotUnique) do
      BitvavoItem.transaction(requires_new: true) { duplicate.save!(validate: false) }
    end
  end

  test "cards preload counts and warnings without loading raw balances or history" do
    account = bitvavo_accounts(:one)
    account.ensure_account_provider!(accounts(:crypto))
    item = nil
    assert_no_queries_match(/"bitvavo_accounts"\.(\*|"raw_)/) do
      item = @family.bitvavo_items.for_panel.find { |record| record.id == account.bitvavo_item_id }
    end
    ids = item.accounts.map(&:id)
    assert_no_queries do
      assert_equal I18n.t("bitvavo_items.bitvavo_item.sync_status.all_synced", count: 1), item.sync_status_summary
      assert_equal 0, item.unlinked_accounts_count
      assert_empty item.accounts_with_warnings(ids)
    end
  end

  test "builds no client without credentials" do
    @item.update_columns(api_key: "   ")

    assert_nil @item.reload.bitvavo_provider
  end

  test "builds a client from the stored credentials" do
    assert_instance_of Provider::Bitvavo, @item.bitvavo_provider
  end

  test "is syncable with the family's other connections until scheduled for deletion" do
    assert_includes @family.bitvavo_items.syncable, @item

    @item.update!(scheduled_for_deletion: true)

    assert_not_includes @family.bitvavo_items.syncable, @item
  end

  test "sets Bitvavo's institution defaults" do
    @item.set_bitvavo_institution_defaults!

    assert_equal "Bitvavo", @item.institution_name
    assert_equal "bitvavo.com", @item.institution_domain
    assert_equal BitvavoItem::BRAND_COLOR, @item.institution_color
  end

  test "combined account ids are scoped by connection" do
    other_item = BitvavoItem.create!(family: @family, name: "Other Bitvavo", api_key: "other_key", api_secret: "other_secret")

    @item.bitvavo_accounts.create!(name: "Main", account_id: "combined", account_type: "combined", currency: "EUR")
    other_account = other_item.bitvavo_accounts.create!(name: "Other", account_id: "combined", account_type: "combined", currency: "EUR")

    assert other_account.persisted?
    assert_raises(ActiveRecord::RecordNotUnique) do
      @item.bitvavo_accounts.create!(name: "Again", account_id: "combined", account_type: "combined", currency: "EUR")
    end
  end

  test "unlinking keeps the Sure account and its holdings" do
    bitvavo_account = @item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")
    account = Account.create_from_bitvavo_account(bitvavo_account)
    link = bitvavo_account.ensure_account_provider!(account)
    security = Security.create!(ticker: "CRYPTO:ETH", name: "ETH", exchange_operating_mic: "BNCX")
    holding = account.holdings.create!(security: security, qty: 1, amount: 2000, price: 2000, currency: "EUR",
                                       date: Date.current, account_provider_id: link.id)

    results = @item.unlink_all!

    assert_equal [ [ link.id ] ], results.map { |result| result[:provider_link_ids] }
    assert_nil bitvavo_account.reload.account_provider
    assert Account.exists?(account.id)
    assert_nil holding.reload.account_provider_id
  end

  test "a failed unlink records the link and leaves it intact" do
    provider_account = bitvavo_accounts(:one)
    link = provider_account.ensure_account_provider!(accounts(:crypto))
    AccountProvider.any_instance.stubs(:destroy!).raises(ActiveRecord::RecordNotDestroyed, "blocked")

    assert_equal :unlink_failed, provider_account.bitvavo_item.disconnect
    assert_equal link, provider_account.reload.account_provider
    assert DebugLogEntry.exists?(family: @family, provider_key: "bitvavo", account_provider: link, source: "BitvavoItem")
  end

  test "lists the warnings of the accounts it is asked about" do
    bitvavo_account = @item.bitvavo_accounts.create!(
      name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR",
      extra: { "bitvavo" => { "missing_prices" => [ "XYZ" ], "staking_carried_forward" => true, "stale_rate" => false } }
    )
    account = Account.create_from_bitvavo_account(bitvavo_account)
    bitvavo_account.ensure_account_provider!(account)

    assert_equal [ bitvavo_account ], @item.accounts_with_warnings([ account.id ])
    assert_empty @item.accounts_with_warnings([])
    assert_equal [
      I18n.t("bitvavo_items.bitvavo_item.missing_prices_warning", symbols: "XYZ"),
      I18n.t("bitvavo_items.bitvavo_item.staking_carried_forward_warning")
    ], bitvavo_account.warning_messages
  end

  test "encrypts credentials when active record encryption is configured" do
    skip "Encryption not configured" unless BitvavoItem.encryption_ready?

    quoted_id = BitvavoItem.connection.quote(@item.id)
    raw = BitvavoItem.connection.select_one("SELECT api_key, api_secret FROM bitvavo_items WHERE id = #{quoted_id}")
    assert_not_equal "test_key", raw["api_key"]
    assert_not_equal "test_secret", raw["api_secret"]
  end
end
