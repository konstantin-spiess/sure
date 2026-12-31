# frozen_string_literal: true

require "test_helper"

class BitvavoItemsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    SyncJob.stubs(:perform_later)

    @family = families(:dylan_family)
    @existing_item = bitvavo_items(:one)
    bitvavo_items(:requires_update).update!(scheduled_for_deletion: true)
    @second_item = BitvavoItem.create!(
      family: @family,
      name: "Business Bitvavo",
      api_key: "second_bitvavo_key",
      api_secret: "second_bitvavo_secret"
    )
  end

  test "create adds a new bitvavo connection without overwriting existing credentials" do
    existing_key = @existing_item.api_key
    existing_secret = @existing_item.api_secret

    assert_difference "BitvavoItem.count", 1 do
      post bitvavo_items_url, params: {
        bitvavo_item: {
          name: "Joint Bitvavo",
          api_key: "joint_bitvavo_key",
          api_secret: "joint_bitvavo_secret"
        }
      }
    end

    assert_redirected_to settings_providers_path
    assert_equal existing_key, @existing_item.reload.api_key
    assert_equal existing_secret, @existing_item.api_secret
    assert_equal "joint_bitvavo_key", @family.bitvavo_items.find_by!(name: "Joint Bitvavo").api_key
  end

  test "update changes only the selected bitvavo connection" do
    existing_key = @existing_item.api_key

    patch bitvavo_item_url(@second_item), params: {
      bitvavo_item: {
        name: "Renamed Business Bitvavo",
        api_key: "updated_second_key",
        api_secret: "updated_second_secret"
      }
    }

    assert_redirected_to settings_providers_path
    assert_equal existing_key, @existing_item.reload.api_key
    assert_equal "Renamed Business Bitvavo", @second_item.reload.name
    assert_equal "updated_second_key", @second_item.api_key
    assert_equal "updated_second_secret", @second_item.api_secret
  end

  test "blank secret update preserves the selected bitvavo credentials" do
    original_key = @second_item.api_key
    original_secret = @second_item.api_secret

    patch bitvavo_item_url(@second_item), params: {
      bitvavo_item: {
        name: "Renamed Business Bitvavo",
        api_key: "",
        api_secret: ""
      }
    }

    assert_redirected_to settings_providers_path
    assert_equal "Renamed Business Bitvavo", @second_item.reload.name
    assert_equal original_key, @second_item.api_key
    assert_equal original_secret, @second_item.api_secret
  end

  test "duplicate creates and updates do not overwrite or echo credentials" do
    params = { bitvavo_item: { name: "Duplicate", api_key: " #{@existing_item.api_key} ", api_secret: "another_secret" } }
    assert_no_difference "BitvavoItem.count" do
      post bitvavo_items_url, params: params, as: :turbo_stream
    end
    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "bitvavo-providers-panel"
    assert_includes response.body, "has already been taken"
    assert_not_includes response.body, @existing_item.api_key
    assert_not_includes response.body, @existing_item.api_secret
    assert_not_includes response.body, "another_secret"

    original = @second_item.api_key
    patch bitvavo_item_url(@second_item), params: params
    assert_equal original, @second_item.reload.api_key
    assert_includes flash[:alert], "has already been taken"
  end

  test "create rejects whitespace-only credentials" do
    assert_no_difference "BitvavoItem.count" do
      post bitvavo_items_url, params: {
        bitvavo_item: {
          name: "Blank Bitvavo",
          api_key: "   ",
          api_secret: "\n"
        }
      }
    end

    assert_redirected_to settings_providers_path
    assert_match(/API key can't be blank/i, flash[:alert])
  end

  test "invalid create from the page shows the error in the panel" do
    post bitvavo_items_url,
         params: { bitvavo_item: { name: "Blank Bitvavo", api_key: "   ", api_secret: "\n" } },
         as: :turbo_stream

    assert_turbo_stream status: :unprocessable_entity, action: "replace", target: "bitvavo-providers-panel"
    assert_includes response.body, ERB::Util.html_escape("Api key can't be blank")
  end

  # The new connection belongs in Your connections, so the page reloads.
  test "create from the page still reloads Bank sync" do
    post bitvavo_items_url,
         params: { bitvavo_item: { name: "Joint Bitvavo", api_key: "joint_bitvavo_key", api_secret: "joint_bitvavo_secret" } },
         as: :turbo_stream

    assert_redirected_to settings_providers_path
  end

  # Redirecting back to Bank sync collapses the open connection row. The panel
  # root carries the id, so it is replaced rather than nested inside itself.
  test "update from the page re-renders the panel in place" do
    patch bitvavo_item_url(@second_item),
          params: { bitvavo_item: { name: "Renamed Business Bitvavo" } },
          as: :turbo_stream

    assert_turbo_stream action: "replace", target: "bitvavo-providers-panel"
    assert_includes response.body, %(id="bitvavo-providers-panel")
    assert_equal "Renamed Business Bitvavo", @second_item.reload.name
  end

  test "select accounts requires an explicit connection when multiple bitvavo items exist" do
    get select_accounts_bitvavo_items_url, params: { accountable_type: "Crypto" }

    assert_redirected_to settings_providers_path
    assert_equal "Choose a Bitvavo connection in Provider Settings.", flash[:alert]
  end

  test "select accounts leaves the Add Account modal for Settings at the top level" do
    get select_accounts_bitvavo_items_url, params: { accountable_type: "Crypto" }, headers: { "Turbo-Frame" => "modal" }

    # A redirect would be followed inside the frame and the flash lost.
    assert_response :success
    assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", settings_providers_path
    assert_equal I18n.t("bitvavo_items.select_accounts.select_connection"), flash[:alert]
  end

  test "select accounts targets selected bitvavo item" do
    get select_accounts_bitvavo_items_url, params: {
      bitvavo_item_id: @second_item.id,
      accountable_type: "Crypto"
    }

    assert_redirected_to setup_accounts_bitvavo_item_path(@second_item, return_to: nil)
  end

  test "select accounts rejects hostless and encoded return paths" do
    [ "///evil.example", "/%2fevil.example", "/\\evil.example", "/no-such-route-here" ].each do |return_to|
      get select_accounts_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        accountable_type: "Crypto",
        return_to: return_to
      }

      assert_redirected_to setup_accounts_bitvavo_item_path(@second_item, return_to: nil)
    end
  end

  test "select accounts rejects protocol-relative return paths" do
    get select_accounts_bitvavo_items_url, params: {
      bitvavo_item_id: @second_item.id,
      accountable_type: "Crypto",
      return_to: "//evil.example/accounts"
    }

    assert_redirected_to setup_accounts_bitvavo_item_path(@second_item, return_to: nil)
  end

  test "sync only queues a sync for the selected bitvavo item" do
    assert_difference -> { Sync.where(syncable: @second_item).count }, 1 do
      assert_no_difference -> { Sync.where(syncable: @existing_item).count } do
        post sync_bitvavo_item_url(@second_item)
      end
    end

    assert_response :redirect
  end

  # Redirecting back to Bank sync would collapse the open connection row.
  test "sync from the panel re-renders the panel in place" do
    post sync_bitvavo_item_url(@second_item, source: "panel"), as: :turbo_stream

    assert_turbo_stream action: "replace", target: "bitvavo-providers-panel"
    assert_includes response.body, I18n.t("settings.providers.sync_provider_in_progress")
    assert @second_item.reload.syncing?
  end

  test "setup accounts creates crypto exchange account for selected item only" do
    first_account = bitvavo_accounts(:one)
    second_account = @second_item.bitvavo_accounts.create!(
      name: "Second Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(success: true, failures: [])

    assert_difference "Account.count", 1 do
      post complete_account_setup_bitvavo_item_url(@second_item), params: {
        selected_accounts: [ second_account.id ]
      }
    end

    assert_redirected_to accounts_path
    assert_nil first_account.reload.current_account
    assert_equal "Crypto", second_account.reload.current_account.accountable_type
    assert_equal "exchange", second_account.current_account.accountable.subtype
  end

  test "link existing account links manual crypto exchange account to selected bitvavo account" do
    manual_account = manual_crypto_exchange_account
    bitvavo_account = @second_item.bitvavo_accounts.create!(
      name: "Bitvavo",
      account_id: "combined",
      account_type: "combined",
      currency: "EUR",
      current_balance: 1000
    )

    assert_difference "AccountProvider.count", 1 do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: manual_account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to accounts_path
    assert_equal manual_account, bitvavo_account.reload.current_account
  end

  test "link existing account requires explicit connection when multiple items exist" do
    account = manual_crypto_exchange_account

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        account_id: account.id,
        bitvavo_account_id: "combined"
      }
    end

    assert_redirected_to settings_providers_path
    assert_equal "Choose a Bitvavo connection before linking accounts.", flash[:alert]
  end

  test "link existing account rejects non crypto accounts" do
    account = @family.accounts.create!(
      name: "Manual Checking",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )
    bitvavo_account = @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to account_path(account)
  end

  test "link existing account rejects accounts with existing provider links" do
    account = manual_crypto_exchange_account
    linked_bitvavo_account = bitvavo_accounts(:one)
    AccountProvider.create!(account: account, provider: linked_bitvavo_account)
    bitvavo_account = @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to account_path(account)
  end

  test "link existing account rejects bitvavo accounts already linked elsewhere" do
    linked_account = manual_crypto_exchange_account
    available_account = manual_crypto_exchange_account
    bitvavo_account = @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")
    AccountProvider.create!(account: linked_account, provider: bitvavo_account)

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id,
        account_id: available_account.id,
        bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to account_path(available_account)
  end

  test "select existing account renders selected bitvavo item id" do
    account = manual_crypto_exchange_account
    @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")

    get select_existing_account_bitvavo_items_url, params: {
      bitvavo_item_id: @second_item.id,
      account_id: account.id
    }

    assert_response :success
    assert_includes @response.body, %(name="bitvavo_item_id")
    assert_includes @response.body, %(value="#{@second_item.id}")
  end

  # The figure on the setup screen is what the user checks the import against,
  # so it is in the currency the account will be created in, not Bitvavo's EUR.
  test "setup accounts shows the balance in the family currency" do
    ensure_tailwind_build
    @family.update!(currency: "USD")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    @second_item.bitvavo_accounts.create!(
      name: "Bitvavo", account_id: "combined", account_type: "combined",
      currency: "EUR", current_balance: 1_000
    )

    get setup_accounts_bitvavo_item_url(@second_item)

    assert_response :success
    assert_includes @response.body, "$1,100.00"
    assert_includes @response.body, "USD"
  end

  # With no rate the account opens at zero, so the screen says zero.
  test "setup accounts shows zero when the balance cannot be converted" do
    ensure_tailwind_build
    @family.update!(currency: "USD")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    @second_item.bitvavo_accounts.create!(
      name: "Bitvavo", account_id: "combined", account_type: "combined",
      currency: "EUR", current_balance: 1_000
    )

    get setup_accounts_bitvavo_item_url(@second_item)

    assert_response :success
    assert_match %r{text-primary">\$0\.00<}, @response.body
    assert_no_match %r{text-primary">€1,000\.00<}, @response.body
  end

  test "cannot access another family's bitvavo item" do
    other_item = BitvavoItem.create!(
      family: families(:empty),
      name: "Other Bitvavo",
      api_key: "other_key",
      api_secret: "other_secret"
    )

    get setup_accounts_bitvavo_item_url(other_item)

    assert_response :not_found
  end

  test "create saves the connection with Bitvavo's defaults and queues its first sync" do
    assert_difference -> { Sync.where(syncable_type: "BitvavoItem").count }, 1 do
      post bitvavo_items_url, params: {
        bitvavo_item: { name: "Joint Bitvavo", api_key: "joint_key", api_secret: "joint_secret", sync_start_date: "2026-01-01" }
      }
    end

    item = @family.bitvavo_items.find_by!(name: "Joint Bitvavo")
    assert_equal "Bitvavo", item.institution_name
    assert_equal BitvavoItem::BRAND_COLOR, item.institution_color
    assert_equal Date.new(2026, 1, 1), item.sync_start_date.to_date
    assert item.syncing?
  end

  test "non-admins cannot manage connections" do
    sign_in users(:family_member)

    assert_no_difference "BitvavoItem.count" do
      post bitvavo_items_url, params: { bitvavo_item: { name: "Member Bitvavo", api_key: "k", api_secret: "s" } }
    end
    assert_no_difference -> { Sync.where(syncable: @second_item).count } do
      post sync_bitvavo_item_url(@second_item)
    end
    patch bitvavo_item_url(@second_item), params: { bitvavo_item: { name: "Renamed by member" } }
    delete bitvavo_item_url(@second_item)

    assert_equal "Business Bitvavo", @second_item.reload.name
    assert_not @second_item.scheduled_for_deletion?
  end

  test "another family's connection cannot be synced, linked or deleted" do
    other_item = BitvavoItem.create!(family: families(:empty), name: "Other Bitvavo", api_key: "other_key", api_secret: "other_secret")
    other_account = other_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")
    account = manual_crypto_exchange_account

    post sync_bitvavo_item_url(other_item)
    assert_response :not_found
    delete bitvavo_item_url(other_item)
    assert_response :not_found

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: other_item.id, account_id: account.id, bitvavo_account_id: other_account.id
      }
    end
    assert_no_difference "Account.count" do
      post complete_account_setup_bitvavo_item_url(other_item), params: { selected_accounts: [ other_account.id ] }
    end
    assert_not other_item.reload.scheduled_for_deletion?
    assert_empty Sync.where(syncable: other_item)
  end

  test "setup creates a linked exchange account that opens at zero" do
    @family.update!(currency: "EUR")
    bitvavo_account = @second_item.bitvavo_accounts.create!(
      name: "Bitvavo", account_id: "combined", account_type: "combined",
      currency: "EUR", current_balance: 2_050, raw_payload: { "cash_eur" => "50.0", "assets" => [] }
    )

    post complete_account_setup_bitvavo_item_url(@second_item), params: { selected_accounts: [ bitvavo_account.id ] }

    account = bitvavo_account.reload.current_account
    assert_equal "Crypto", account.accountable_type
    assert_equal "exchange", account.accountable.subtype
    assert account.has_opening_anchor?
    assert_equal 0, account.opening_anchor_balance
    assert_equal BigDecimal("2050"), account.balance
    assert_not @second_item.reload.pending_account_setup?
    assert_equal I18n.t("bitvavo_items.complete_account_setup.success", count: 1), flash[:notice]
  end

  test "replaying setup cannot process another user's linked account" do
    provider_account = bitvavo_accounts(:one)
    provider_account.update!(raw_payload: { "cash_eur" => "2050", "assets" => [] })
    account = manual_crypto_exchange_account
    provider_account.ensure_account_provider!(account)
    account.update!(owner: users(:family_member), balance: 1234, cash_balance: 1234)
    account.account_shares.destroy_all
    assert_not AccountPolicy.new(users(:family_admin), account.reload).permits?(:write)

    BitvavoAccount::Processor.any_instance.expects(:process).never
    assert_no_difference -> { @existing_item.syncs.count } do
      submit_setup
    end

    assert_equal 1234, account.reload.balance
    assert_equal I18n.t("bitvavo_items.complete_account_setup.no_accounts"), flash[:notice]
  end

  test "a failed link rolls back the new account and records the failure" do
    BitvavoAccount.any_instance.stubs(:ensure_account_provider!).raises(ActiveRecord::RecordNotSaved)

    assert_no_difference [ "Account.count", "AccountProvider.count" ] do
      submit_setup
    end

    assert @existing_item.reload.pending_account_setup?
    assert_equal I18n.t("bitvavo_items.complete_account_setup.setup_failed", count: 1), flash[:alert]
    assert DebugLogEntry.exists?(family: @family, provider_key: "bitvavo", source: "BitvavoAccount")
  end

  test "a processor exception after linking reports the partial failure and schedules a retry" do
    BitvavoAccount::Processor.any_instance.stubs(:process).raises(StandardError, "processing failed")
    assert_setup_retry
  end

  test "an unsuccessful processor result after linking reports the partial failure and schedules a retry" do
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(success: false, failures: [ { kind: "holding" } ])
    assert_setup_retry
  end

  test "a rejected deletion job leaves the connection available for retry" do
    DestroyJob.stubs(:perform_later).returns(false)
    assert_disconnect_retry
  end

  test "a raised deletion error leaves the connection available for retry" do
    DestroyJob.stubs(:perform_later).raises(StandardError, "queue unavailable")
    assert_disconnect_retry
  end

  test "the panel and accounts page show the remedy for a rejected IP address" do
    message = I18n.t("bitvavo_item.syncer.errors.ip_not_allowed")
    @existing_item.update!(status: :requires_update)
    @existing_item.syncs.create!(status: :failed, error: message)
    bitvavo_accounts(:one).ensure_account_provider!(accounts(:crypto))

    get connect_form_settings_providers_path(provider_key: "bitvavo")
    assert_response :success
    assert_select "#bitvavo-providers-panel p", text: message

    get accounts_path
    assert_response :success
    assert_select "#bitvavo_item_#{@existing_item.id} p", text: message
  end

  test "destroy unlinks every account, keeps it, and schedules the connection's deletion" do
    bitvavo_account = @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")
    account = manual_crypto_exchange_account
    AccountProvider.create!(account: account, provider: bitvavo_account)

    delete bitvavo_item_url(@second_item)

    assert_redirected_to settings_providers_path
    assert @second_item.reload.scheduled_for_deletion?
    assert_nil bitvavo_account.reload.account_provider
    assert Account.exists?(account.id)
  end

  test "destroy does not schedule deletion when unlinking an account fails" do
    BitvavoItem.any_instance.stubs(:unlink_all!).returns([
      { provider_account_id: SecureRandom.uuid, name: "Bitvavo", provider_link_ids: [], error: "boom" }
    ])
    BitvavoItem.any_instance.expects(:destroy_later).never

    delete bitvavo_item_url(@second_item)

    assert_redirected_to settings_providers_path
    assert_equal I18n.t("bitvavo_items.destroy.unlink_failed"), flash[:alert]
  end

  test "link existing account rejects an account the admin cannot write" do
    account = manual_crypto_exchange_account
    account.account_shares.destroy_all
    account.update!(owner: users(:family_member))
    bitvavo_account = @second_item.bitvavo_accounts.create!(name: "Bitvavo", account_id: "combined", account_type: "combined", currency: "EUR")

    assert_no_difference "AccountProvider.count" do
      post link_existing_account_bitvavo_items_url, params: {
        bitvavo_item_id: @second_item.id, account_id: account.id, bitvavo_account_id: bitvavo_account.id
      }
    end

    assert_redirected_to accounts_path
    assert_nil bitvavo_account.reload.current_account
  end

  test "complete account setup returns to a safe return_to path only" do
    BitvavoAccount::Processor.any_instance.stubs(:process).returns(success: true, failures: [])

    { settings_providers_path => settings_providers_path,
      "//evil.example/accounts" => accounts_path,
      "\\evil" => accounts_path,
      "/%2Fevil" => accounts_path }.each do |return_to, expected|
      bitvavo_account = @second_item.bitvavo_accounts.find_or_create_by!(account_id: "combined") do |record|
        record.assign_attributes(name: "Bitvavo", account_type: "combined", currency: "EUR", current_balance: 0)
      end
      bitvavo_account.account_provider&.destroy!

      post complete_account_setup_bitvavo_item_url(@second_item), params: {
        selected_accounts: [ bitvavo_account.id ], return_to: return_to
      }

      assert_redirected_to expected, "return_to #{return_to.inspect}"
    end
  end

  private

    def submit_setup
      post complete_account_setup_bitvavo_item_path(@existing_item), params: { selected_accounts: [ bitvavo_accounts(:one).id ] }
    end

    def assert_setup_retry
      assert_difference -> { @existing_item.syncs.count }, 1 do
        submit_setup
      end
      assert bitvavo_accounts(:one).reload.account_provider
      assert_not @existing_item.reload.pending_account_setup?
      assert_nil flash[:notice]
      assert_equal I18n.t("bitvavo_items.complete_account_setup.processing_failed"), flash[:alert]
    end

    def assert_disconnect_retry
      delete bitvavo_item_path(@existing_item)
      assert_redirected_to settings_providers_path
      assert_not @existing_item.reload.scheduled_for_deletion?
      assert @existing_item.credentials_configured?
      assert_nil flash[:notice]
      assert_equal I18n.t("bitvavo_items.destroy.enqueue_failed"), flash[:alert]
    end

    def manual_crypto_exchange_account
      @family.accounts.create!(
        name: "Manual Crypto",
        balance: 0,
        currency: "EUR",
        accountable: Crypto.create!(subtype: "exchange")
      )
    end
end
