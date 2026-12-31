# frozen_string_literal: true

require "test_helper"
require "uri"

class Provider::BitvavoAdapterTest < ActiveSupport::TestCase
  setup do
    bitvavo_items(:requires_update).update!(scheduled_for_deletion: true)
  end

  test "supports Crypto accounts only" do
    assert_includes Provider::BitvavoAdapter.supported_account_types, "Crypto"
    assert_not_includes Provider::BitvavoAdapter.supported_account_types, "Depository"
  end

  test "returns fallback connection config when no credentials exist yet" do
    family = families(:empty)
    configs = Provider::BitvavoAdapter.connection_configs(family: family)

    assert_equal 1, configs.length
    assert_equal "bitvavo", configs.first[:key]
    assert_equal I18n.t("bitvavo_items.provider_connection.default_name"), configs.first[:name]
    assert configs.first[:can_connect]
  end

  test "returns one connection config per credentialed bitvavo item" do
    family = families(:dylan_family)
    first_item = bitvavo_items(:one)
    second_item = BitvavoItem.create!(
      family: family,
      name: "Business Bitvavo",
      api_key: "second_bitvavo_key",
      api_secret: "second_bitvavo_secret"
    )

    configs = Provider::BitvavoAdapter.connection_configs(family: family)

    assert_equal [ "bitvavo_#{second_item.id}", "bitvavo_#{first_item.id}" ], configs.map { |config| config[:key] }
    assert_equal [
      I18n.t("bitvavo_items.provider_connection.name", name: second_item.name),
      I18n.t("bitvavo_items.provider_connection.name", name: first_item.name)
    ], configs.map { |config| config[:name] }

    new_account_uri = URI.parse(configs.first[:new_account_path].call("Crypto", "/accounts"))
    assert_equal "/bitvavo_items/select_accounts", new_account_uri.path
    assert_includes new_account_uri.query, "bitvavo_item_id=#{second_item.id}"

    existing_account_uri = URI.parse(configs.first[:existing_account_path].call(accounts(:crypto).id))
    assert_equal "/bitvavo_items/select_existing_account", existing_account_uri.path
    assert_includes existing_account_uri.query, "bitvavo_item_id=#{second_item.id}"
  end

  test "connection configs ignore whitespace-only credentials" do
    family = families(:dylan_family)
    blank_item = BitvavoItem.create!(
      family: family,
      name: "Blank Bitvavo",
      api_key: "temporary_key",
      api_secret: "temporary_secret"
    )
    blank_item.update_columns(api_key: "   ", api_secret: "   ")

    configs = Provider::BitvavoAdapter.connection_configs(family: family)

    assert_equal [ "bitvavo_#{bitvavo_items(:one).id}" ], configs.map { |config| config[:key] }
  end

  test "build_provider returns nil when family is nil" do
    assert_nil Provider::BitvavoAdapter.build_provider(family: nil)
  end

  test "build_provider returns nil when family has no bitvavo items" do
    assert_nil Provider::BitvavoAdapter.build_provider(family: families(:empty))
  end

  test "build_provider returns Bitvavo provider when only one credentialed item exists" do
    provider = Provider::BitvavoAdapter.build_provider(family: families(:dylan_family))

    assert_instance_of Provider::Bitvavo, provider
  end

  test "build_provider requires explicit item when multiple credentialed items exist" do
    family = families(:dylan_family)
    BitvavoItem.create!(
      family: family,
      name: "Second Bitvavo",
      api_key: "second_bitvavo_key",
      api_secret: "second_bitvavo_secret"
    )

    assert_nil Provider::BitvavoAdapter.build_provider(family: family)
  end

  test "build_provider uses explicit bitvavo item credentials" do
    family = families(:dylan_family)
    second_item = BitvavoItem.create!(
      family: family,
      name: "Second Bitvavo",
      api_key: " second_bitvavo_key \n",
      api_secret: " second_bitvavo_secret \n"
    )

    client = mock
    Provider::Bitvavo.expects(:new).with(api_key: "second_bitvavo_key", api_secret: "second_bitvavo_secret").returns(client)

    assert_same client, Provider::BitvavoAdapter.build_provider(family: family, bitvavo_item_id: second_item.id)
  end

  test "build_provider refuses bitvavo items outside the family" do
    family = families(:dylan_family)
    other_item = BitvavoItem.create!(
      family: families(:empty),
      name: "Other Bitvavo",
      api_key: "other_bitvavo_key",
      api_secret: "other_bitvavo_secret"
    )

    assert_nil Provider::BitvavoAdapter.build_provider(family: family, bitvavo_item_id: other_item.id)
  end

  test "build_provider refuses explicit bitvavo item without usable credentials" do
    family = families(:dylan_family)
    blank_item = BitvavoItem.create!(
      family: family,
      name: "Blank Bitvavo",
      api_key: "temporary_key",
      api_secret: "temporary_secret"
    )
    blank_item.update_columns(api_key: "   ", api_secret: "   ")

    assert_nil Provider::BitvavoAdapter.build_provider(family: family, bitvavo_item_id: blank_item.id)
  end
end
