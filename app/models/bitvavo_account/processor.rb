# frozen_string_literal: true

# Applies the combined account's latest snapshot to its linked Sure account:
# today's holdings, then the balance and cash in the family currency.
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

    cash_eur = snapshot_cash!

    holdings_result = BitvavoAccount::HoldingsProcessor.new(bitvavo_account).process
    failures = Array(holdings_result&.dig(:failures))
    process_account!(cash_eur)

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

    # Check the totals before an empty asset list can close positions.
    def snapshot_cash!
      snapshot = bitvavo_account.raw_payload
      total = bitvavo_account.current_balance
      unless snapshot.is_a?(Hash) && snapshot["assets"].is_a?(Array) && total&.finite? && !total.negative?
        raise SnapshotUnavailableError, "Incomplete Bitvavo balance snapshot"
      end

      cash = Provider::Bitvavo.parse_decimal(snapshot["cash_eur"])
      raise SnapshotUnavailableError, "Invalid Bitvavo cash balance" unless cash && !cash.negative?
      cash
    rescue Provider::Bitvavo::ApiError
      raise SnapshotUnavailableError, "Invalid Bitvavo cash balance"
    end

    # Cash is written as well as the total, although the materializer derives
    # cash as total minus holdings either way.
    def process_account!(cash_eur)
      today = Date.current
      balance, stale, rate_date = convert_from_eur(bitvavo_account.current_balance, date: today)
      cash_balance, = convert_from_eur(cash_eur, date: today)

      account.update!(
        balance: balance,
        cash_balance: cash_balance,
        currency: target_currency
      )

      bitvavo_account.update!(extra: bitvavo_account.extra.to_h.deep_merge(build_stale_extra(stale, rate_date, today)))
    end
end
