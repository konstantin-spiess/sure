# frozen_string_literal: true

# Applies the combined account's latest snapshot to its linked Sure account:
# today's holdings, balance and cash, followed by its activity history.
class BitvavoAccount::Processor
  include BitvavoAccount::EurConverter

  class SnapshotUnavailableError < StandardError; end

  attr_reader :bitvavo_account

  def initialize(bitvavo_account)
    @bitvavo_account = bitvavo_account
  end

  # Returns { success:, failures: }, or nil until the account is linked.
  def process
    return unless account.present?

    # Never written without a known snapshot: the balance would read as zero.
    raise SnapshotUnavailableError, "Bitvavo balance snapshot has no assets array" unless snapshot_known?

    holdings_result = BitvavoAccount::HoldingsProcessor.new(bitvavo_account).process
    failures = Array(holdings_result&.dig(:failures))
    process_account!
    failures.concat(BitvavoAccount::ActivityProcessor.new(bitvavo_account).process)

    # The account was created, and anchored, before any of this existed.
    account.ensure_opening_anchor_precedes_entries

    { success: failures.empty?, failures: failures }
  end

  private

    def account
      bitvavo_account.current_account
    end

    def target_currency
      bitvavo_account.bitvavo_item&.family&.currency
    end

    def snapshot_known?
      bitvavo_account.raw_payload&.dig("assets").is_a?(Array)
    end

    # Cash is written as well as the total, although the materializer derives
    # cash as total minus holdings either way.
    def process_account!
      today = Date.current
      balance, stale, rate_date = convert_from_eur((bitvavo_account.current_balance || 0).to_d, date: today)
      cash_balance, = convert_from_eur(BigDecimal(bitvavo_account.raw_payload["cash_eur"].presence || "0"), date: today)

      account.update!(
        balance: balance,
        cash_balance: cash_balance,
        currency: target_currency
      )

      bitvavo_account.update!(extra: bitvavo_account.extra.to_h.deep_merge(build_stale_extra(stale, rate_date, today)))
    end
end
