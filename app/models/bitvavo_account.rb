# frozen_string_literal: true

# The single "combined" account under a Bitvavo connection. It reports in EUR:
# EUR is cash, every other symbol is a coin holding.
class BitvavoAccount < ApplicationRecord
  include Encryptable

  FIAT_CURRENCIES = %w[EUR].freeze

  if encryption_ready?
    encrypts :raw_payload
    encrypts :raw_transactions_payload
  end

  belongs_to :bitvavo_item

  has_one :account_provider, as: :provider, dependent: :destroy
  has_one :account, through: :account_provider, source: :account

  validates :name, :account_id, :account_type, :currency, presence: true

  scope :unlinked, -> { where.missing(:account_provider) }
  scope :for_display, -> { select(:id, :bitvavo_item_id, :name, :currency, :current_balance, :extra).readonly }

  def current_account
    account
  end

  # The balance as the account will open in `currency`, which is zero without
  # a rate (Account.create_from_crypto_exchange_account opens it at zero then).
  def current_balance_in(currency)
    Money.new(current_balance || 0, self.currency).exchange_to(currency)
  rescue Money::ConversionError
    Money.new(0, currency)
  end

  # Localized notes on how far the last sync's figures can be trusted.
  def warning_messages
    meta = extra.to_h["bitvavo"].to_h
    scope = "bitvavo_items.bitvavo_item"
    unposted = meta["unposted"].to_h.sum { |type, count| HistoryRow.never_posted_type?(type) ? 0 : count.to_i }

    [
      (I18n.t("#{scope}.unposted_warning", count: unposted) if unposted.positive?),
      (I18n.t("#{scope}.stale_rate_warning", date: meta["rate_target_date"]) if meta["stale_rate"].to_s == "true"),
      (I18n.t("#{scope}.missing_prices_warning", symbols: Array(meta["missing_prices"]).to_sentence) if Array(meta["missing_prices"]).any?),
      (I18n.t("#{scope}.stale_prices_warning", symbols: Array(meta["stale_prices"]).to_sentence) if Array(meta["stale_prices"]).any?),
      (I18n.t("#{scope}.staking_carried_forward_warning") if meta["staking_carried_forward"].to_s == "true")
    ].compact
  end

  # Both sides can be selected in concurrent dialogs. Recheck eligibility
  # after locking the Sure account first, then the provider account.
  def link_existing_account(target)
    target.with_lock do
      next :unavailable unless target.family_id == bitvavo_item.family_id && target.manual_crypto_exchange?

      with_lock do
        next :unavailable if account_provider

        ensure_account_provider!(target)
        :linked
      end
    end
  rescue StandardError => e
    capture_setup_error(e, "link")
    :failed
  end

  def import_into_new_account
    link = with_lock do
      next if account_provider

      ensure_account_provider!(Account.create_from_bitvavo_account(self))
    end
    return :already_linked unless link

    result = Processor.new(self).process
    return :imported if result && result[:success]

    capture_setup_error(nil, "process")
    :processing_failed
  rescue StandardError => e
    capture_setup_error(e, link ? "process" : "create")
    link ? :processing_failed : :failed
  end

  def ensure_account_provider!(target_account)
    link = AccountProvider.find_or_create_by!(provider: self, account: target_account)
    reset_account_provider
    reset_account
    link
  end

  private
    def capture_setup_error(error, step)
      DebugLogEntry.capture(
        category: "provider_sync_error", level: "error", source: self.class.name,
        message: "Failed to #{step} Bitvavo account", provider_key: "bitvavo",
        family: bitvavo_item.family, account_provider: account_provider&.persisted? ? account_provider : nil,
        metadata: { bitvavo_account_id: id, error_class: error&.class&.name, step: step }
      )
    end
end
