# frozen_string_literal: true

# Turns the combined account's balance snapshot into today's holdings, one per
# coin, valued in the family currency.
class BitvavoAccount::HoldingsProcessor
  include BitvavoAccount::EurConverter

  class SnapshotUnavailableError < StandardError; end

  # A manual remap changes security_id but retains the original provider identity.
  PROVIDER_SECURITY = "COALESCE(provider_security_id, security_id)"

  def initialize(bitvavo_account)
    @bitvavo_account = bitvavo_account
  end

  # Unpriced coins stay in the snapshot so the absence sweep never sells them.
  def process
    return unless account&.accountable_type == "Crypto"

    # A snapshot without an `assets` array is unknown, not empty. Reading it as
    # empty would zero every holding the account has.
    assets = snapshot_assets
    unless assets
      error = SnapshotUnavailableError.new("Bitvavo balance snapshot has no assets array")
      return { success: false, failures: [ log_failure(nil, error) ] }
    end

    # Fails once, before any holding is written, when there is no rate.
    convert_from_eur(1, date: Date.current)

    positions, failures = resolve_positions(assets)
    positions.each do |position|
      failure = import_position(position)
      failures << failure if failure
    end
    mark_absent_provider_holdings_zero!(positions) if failures.none? { |failure| failure[:kind] == "security" }

    { success: failures.empty?, failures: failures }
  rescue StandardError => e
    { success: false, failures: [ log_failure(nil, e) ] }
  end

  private

    attr_reader :bitvavo_account

    def target_currency
      bitvavo_account.bitvavo_item&.family&.currency
    end

    def account
      bitvavo_account.current_account
    end

    def snapshot_assets
      assets = bitvavo_account.raw_payload&.dig("assets")
      assets.is_a?(Array) ? assets : nil
    end

    # Every held coin, grouped by security: two symbols that resolve to one
    # security would otherwise overwrite each other's holding. Returns
    # [positions, failures].
    def resolve_positions(assets)
      failures = []
      positions = {}

      assets.each do |asset|
        symbol = asset["symbol"].to_s
        total = BigDecimal(asset["total"].to_s)
        next unless total.positive?

        security = BitvavoAccount::SecurityResolver.resolve(symbol)
        raise SnapshotUnavailableError, "No security for Bitvavo symbol #{symbol.inspect}" unless security

        position = positions[security.id] ||= {
          security: security, symbol: symbol, quantity: 0.to_d, value_eur: 0.to_d, unrounded_value_eur: 0.to_d, priced: false
        }
        position[:quantity] += total
        unless asset["price_status"] == "missing" || asset["price_eur"].blank?
          position[:priced] = true
          position[:value_eur] += BigDecimal(asset["value_eur"].to_s)
          position[:unrounded_value_eur] += total * BigDecimal(asset["price_eur"].to_s)
        end
      rescue StandardError => e
        failures << log_failure(symbol, e, kind: "security")
      end

      [ positions.values, failures ]
    end

    def import_position(position)
      # A prior sync today may have written a price that has since disappeared.
      # Keep the units but remove that value, just as the imported total does.
      return unless position[:priced] || todays_provider_security_ids.include?(position[:security].id)

      # The amount is the cent-rounded value the account balance is built from;
      # the price is Bitvavo's unrounded one.
      amount, = convert_from_eur(position[:value_eur], date: Date.current)
      price, = convert_from_eur(position[:unrounded_value_eur] / position[:quantity], date: Date.current)

      import_adapter.import_holding(
        security: position[:security],
        quantity: position[:quantity],
        amount: amount,
        currency: target_currency,
        date: Date.current,
        price: price,
        cost_basis: nil,
        external_id: "bitvavo_#{position[:symbol]}_#{Date.current}",
        account_provider_id: bitvavo_account.account_provider&.id,
        source: "bitvavo",
        delete_future_holdings: false
      )
      nil
    rescue StandardError => e
      log_failure(position[:symbol], e)
    end

    def todays_provider_security_ids
      @todays_provider_security_ids ||= provider_holdings.where(date: Date.current).pluck(Arel.sql(PROVIDER_SECURITY)).to_set
    end

    def provider_holdings
      account.holdings.where(account_provider_id: bitvavo_account.account_provider.id)
    end

    def mark_absent_provider_holdings_zero!(positions)
      present_ids = positions.map { |position| position[:security].id }
      latest = provider_holdings
        .select("DISTINCT ON (#{PROVIDER_SECURITY}) holdings.*")
        .order(Arel.sql("#{PROVIDER_SECURITY}, date DESC, id DESC"))
      latest = latest.where("#{PROVIDER_SECURITY} NOT IN (?)", present_ids) if present_ids.any?

      latest.preload(:provider_security, :security).each do |holding|
        next if holding.qty.zero?

        security = holding.provider_security || holding.security
        import_adapter.import_holding(
          security: security,
          quantity: 0,
          amount: 0,
          currency: target_currency,
          date: Date.current,
          price: 0,
          cost_basis: nil,
          external_id: "bitvavo_absent_#{security.id}_#{Date.current}",
          account_provider_id: bitvavo_account.account_provider.id,
          source: "bitvavo",
          delete_future_holdings: false
        )
      end
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    # The converter has already captured its own failure.
    def log_failure(symbol, error, kind: "holding")
      unless error.is_a?(BitvavoAccount::EurConverter::ConversionUnavailableError)
        DebugLogEntry.capture(
          category: "provider_sync_error",
          level: "error",
          message: "Failed to process Bitvavo holding#{" #{symbol}" if symbol.present?}: #{error.message}",
          source: self.class.name,
          provider_key: "bitvavo",
          family: bitvavo_account.bitvavo_item&.family,
          account_provider: bitvavo_account.account_provider,
          metadata: { bitvavo_account_id: bitvavo_account.id, symbol: symbol, error_class: error.class.name }
        )
      end

      { kind: kind, symbol: symbol, error: error.message, error_class: error.class.name }
    end
end
