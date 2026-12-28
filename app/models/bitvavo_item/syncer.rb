# frozen_string_literal: true

# One sync of a Bitvavo connection: credentials, import, account setup state,
# processing of linked accounts, then their balance syncs.
#
# Only a credential, permission or IP-allowlist error marks the connection as
# needing an update. Rate limits, clock skew and server errors fail just this
# sync. Any processing or scheduling failure fails the sync too, rather than
# completing it with part of the account unprocessed.
class BitvavoItem::Syncer
  include SyncStats::Collector

  class ProcessingFailureError < StandardError; end

  # Localized, actionable texts for the sync error, most specific first.
  ERROR_MESSAGE_KEYS = {
    Provider::Bitvavo::AuthenticationError => "authentication",
    Provider::Bitvavo::PermissionError => "permission",
    Provider::Bitvavo::IpNotAllowedError => "ip_not_allowed",
    Provider::Bitvavo::ClockSkewError => "clock_skew",
    Provider::Bitvavo::RateLimitError => "rate_limited",
    Provider::Bitvavo::Error => "api_error",
    BitvavoItem::Importer::StakingBalanceUnavailableError => "staking_unavailable",
    BitvavoItem::Importer::MalformedResponseError => "api_error"
  }.freeze

  attr_reader :bitvavo_item

  def initialize(bitvavo_item)
    @bitvavo_item = bitvavo_item
  end

  def perform_sync(sync)
    update_status_text(sync, I18n.t("bitvavo_item.syncer.checking_credentials"))
    unless bitvavo_item.credentials_configured?
      # Without credentials the item fails its own validation, so only the
      # status column is written.
      bitvavo_item.update_column(:status, "requires_update")
      DebugLogEntry.capture(
        category: "provider_sync_error", level: "warn", source: self.class.name,
        message: "Missing Bitvavo credentials", provider_key: "bitvavo",
        family: bitvavo_item.family, account_provider: account_provider, metadata: { bitvavo_item_id: bitvavo_item.id }
      )
      mark_failed(sync, I18n.t("bitvavo_item.syncer.credentials_invalid"))
      return
    end

    update_status_text(sync, I18n.t("bitvavo_item.syncer.importing_accounts"))
    bitvavo_item.import_latest_bitvavo_data
    bitvavo_item.update!(status: :good) if bitvavo_item.requires_update?

    update_status_text(sync, I18n.t("bitvavo_item.syncer.checking_configuration"))
    collect_setup_stats(sync, provider_accounts: bitvavo_item.bitvavo_accounts.to_a)

    unlinked = bitvavo_item.bitvavo_accounts.unlinked
    linked = bitvavo_item.bitvavo_accounts.joins(:account_provider).joins(:account).merge(Account.visible)

    if unlinked.any?
      bitvavo_item.update!(pending_account_setup: true)
      update_status_text(sync, I18n.t("bitvavo_item.syncer.accounts_need_setup", count: unlinked.count))
    else
      bitvavo_item.update!(pending_account_setup: false)
    end

    return unless linked.any?

    update_status_text(sync, I18n.t("bitvavo_item.syncer.processing_accounts"))
    raise_on_failures!(bitvavo_item.process_accounts)

    update_status_text(sync, I18n.t("bitvavo_item.syncer.calculating_balances"))
    # schedule_account_syncs reports a per-account failure instead of raising;
    # ignoring it would leave that account's balance stale behind a
    # successful sync.
    raise_on_failures!(bitvavo_item.schedule_account_syncs(
      parent_sync: sync,
      window_start_date: sync.window_start_date,
      window_end_date: sync.window_end_date
    ))

    account_ids = linked.map { |bitvavo_account| bitvavo_account.current_account&.id }.compact
    if account_ids.any?
      collect_transaction_stats(sync, account_ids: account_ids, source: "bitvavo")
      collect_trades_stats(sync, account_ids: account_ids, source: "bitvavo")
    end
  rescue *Provider::Bitvavo::CREDENTIAL_ERRORS => e
    bitvavo_item.update!(status: :requires_update)
    fail_sync!(sync, e, level: "warn")
  rescue ProcessingFailureError => e
    mark_failed(sync, e.message)
    raise
  rescue StandardError => e
    fail_sync!(sync, e, level: "error")
  end

  def perform_post_sync
  end

  private

    def update_status_text(sync, text)
      sync.update!(status_text: text) if sync.respond_to?(:status_text)
    end

    def raise_on_failures!(results)
      failures = Array(results).select { |result| result[:success] == false }
      return if failures.empty?

      message = I18n.t("bitvavo_item.syncer.processing_failed", count: failures.count)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: message,
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_item.family,
        account_provider: account_provider,
        metadata: { bitvavo_item_id: bitvavo_item.id, failures: failures }
      )
      raise ProcessingFailureError, message
    end

    def account_provider
      bitvavo_item.bitvavo_accounts.find_by(account_id: BitvavoItem::Importer::ACCOUNT_ID)&.account_provider
    end

    def fail_sync!(sync, error, level:)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: level,
        message: "Bitvavo sync failed (#{error.class.name})",
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_item.family,
        account_provider: account_provider,
        metadata: {
          bitvavo_item_id: bitvavo_item.id,
          error_class: error.class.name,
          error_code: error.respond_to?(:error_code) ? error.error_code : nil,
          http_status: error.respond_to?(:http_status) ? error.http_status : nil
        }
      )

      # Sync#perform persists the raised message again after the job fails.
      message = error_message_for(error)
      mark_failed(sync, message)
      raise error, message
    end

    def error_message_for(error)
      key = ERROR_MESSAGE_KEYS.find { |klass, _| error.is_a?(klass) }&.last
      return I18n.t("bitvavo_item.syncer.errors.unexpected") unless key

      code = (error.error_code || error.http_status if error.is_a?(Provider::Bitvavo::Error))
      I18n.t("bitvavo_item.syncer.errors.#{key}", code: code || "-")
    end

    def mark_failed(sync, error_message)
      sync.start! if sync.respond_to?(:may_start?) && sync.may_start?

      if sync.respond_to?(:may_fail?) && sync.may_fail?
        sync.fail!
      elsif sync.respond_to?(:status)
        sync.update!(status: :failed)
      end

      sync.update!(error: error_message) if sync.respond_to?(:error)
      sync.update!(status_text: error_message) if sync.respond_to?(:status_text)
    end
end
