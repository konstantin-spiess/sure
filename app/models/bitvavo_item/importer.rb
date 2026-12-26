# frozen_string_literal: true

# Fetches a Bitvavo connection's balances and history for its combined BitvavoAccount.
#
# A coin's quantity is available + inOrder + staked: coins locked in fixed
# staking move from /balance to /stakingBalance, while flexible staking stays
# in /balance. EUR is cash, never a holding.
class BitvavoItem::Importer
  ACCOUNT_ID = "combined"
  CASH_CURRENCY = "EUR"

  # A response row Bitvavo should never send: not an object, no symbol, or a
  # negative amount. The snapshot is then unknown rather than partly right.
  class MalformedResponseError < StandardError; end

  # /stakingBalance failed and there is no earlier snapshot to carry forward.
  class StakingBalanceUnavailableError < StandardError; end

  attr_reader :bitvavo_item, :bitvavo_provider

  def initialize(bitvavo_item, bitvavo_provider:)
    @bitvavo_item = bitvavo_item
    @bitvavo_provider = bitvavo_provider
  end

  # Fetch the complete history before replacing either snapshot.
  def import
    balance = bitvavo_provider.balance
    balance_amounts = parse_balance(balance)
    staking, staking_status, staking_amounts = fetch_staking_balance
    tickers = ticker_index(bitvavo_provider.ticker_prices)

    cash_eur, assets = build_assets(balance_amounts, staking_amounts, tickers)
    total_eur = (cash_eur + assets.sum { |asset| asset[:value_eur] }).round(2)
    history = BitvavoItem::History.new(bitvavo_item, bitvavo_provider, existing_account).fetch
    activity_tickers = activity_tickers_eur(history.fetch("history"), assets, tickers)
    capture_new_missing_prices(symbols_with(assets, "missing"))
    fetched_at = Time.current.iso8601

    bitvavo_account = nil
    BitvavoItem.transaction do
      bitvavo_account = upsert_bitvavo_account(
        raw_payload: {
          "balance" => balance,
          "staking_balance" => staking,
          "staking_balance_status" => staking_status,
          "cash_eur" => decimal_string(cash_eur),
          "assets" => assets.map { |asset| serialize_asset(asset) },
          "activity_tickers_eur" => activity_tickers,
          "fetched_at" => fetched_at
        },
        history: history,
        total_eur: total_eur,
        assets: assets,
        staking_status: staking_status
      )

      bitvavo_item.upsert_bitvavo_snapshot!({
        "asset_symbols" => assets.map { |asset| asset[:symbol] },
        "staking_balance_status" => staking_status,
        "fetched_at" => fetched_at
      })
    end

    {
      success: true,
      account_id: bitvavo_account.id,
      assets_imported: assets.size,
      total_eur: total_eur,
      staking_balance_status: staking_status
    }
  end

  private

    def existing_account
      @existing_account ||= bitvavo_item.bitvavo_accounts.find_by(account_id: ACCOUNT_ID)
    end

    # Without the carry-forward, coins locked in fixed staking would drop out
    # of the holding (and the balance) for as long as the endpoint fails.
    # Returns [raw rows, "fresh" or "carried_forward", { symbol => staked }].
    def fetch_staking_balance
      staking = bitvavo_provider.staking_balance
      [ staking, "fresh", parse_staking_balance(staking) ]
    rescue Provider::Bitvavo::Error, MalformedResponseError => e
      previous = existing_account&.raw_payload&.dig("staking_balance")
      unless previous.is_a?(Array)
        raise StakingBalanceUnavailableError,
              "Bitvavo staking balance unavailable (#{e.class.name.demodulize}) and no earlier snapshot to carry forward"
      end

      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "Bitvavo staking balance unavailable (#{e.class.name.demodulize}); carrying the previous staked amounts forward",
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_item.family,
        account_provider: existing_account&.account_provider,
        metadata: {
          bitvavo_item_id: bitvavo_item.id,
          bitvavo_account_id: existing_account&.id,
          error_class: e.class.name,
          error_code: e.respond_to?(:error_code) ? e.error_code : nil
        }
      )
      [ previous, "carried_forward", parse_staking_balance(previous) ]
    end

    # { "ETH" => { available:, in_order: } }, summed should a symbol repeat.
    def parse_balance(rows)
      raise MalformedResponseError, "Bitvavo /balance did not return a list" unless rows.is_a?(Array)

      rows.each_with_object({}) do |row, amounts|
        symbol = symbol_of(row, "/balance")
        entry = amounts[symbol] ||= { available: 0.to_d, in_order: 0.to_d }
        entry[:available] += amount_of(row, "available", "/balance")
        entry[:in_order] += amount_of(row, "inOrder", "/balance")
      end
    end

    # { "ETH" => staked }
    def parse_staking_balance(rows)
      raise MalformedResponseError, "Bitvavo /stakingBalance did not return a list" unless rows.is_a?(Array)

      rows.each_with_object(Hash.new(0.to_d)) do |row, amounts|
        amounts[symbol_of(row, "/stakingBalance")] += amount_of(row, "amount", "/stakingBalance")
      end
    end

    def symbol_of(row, endpoint)
      raise MalformedResponseError, "Bitvavo #{endpoint} row is not an object" unless row.is_a?(Hash)

      symbol = row["symbol"]
      raise MalformedResponseError, "Bitvavo #{endpoint} row has an invalid symbol" unless symbol.is_a?(String)

      symbol = symbol.strip.upcase
      raise MalformedResponseError, "Bitvavo #{endpoint} row has no symbol" if symbol.blank?

      symbol
    end

    # An incomplete row must never masquerade as an empty position.
    def amount_of(row, key, endpoint)
      amount = Provider::Bitvavo.parse_decimal(row[key])
      raise MalformedResponseError, "Bitvavo #{endpoint} is missing #{key}" if amount.nil?
      raise MalformedResponseError, "Bitvavo #{endpoint} has a negative #{key} for #{row["symbol"]}" if amount.negative?

      amount
    end

    def ticker_index(rows)
      raise MalformedResponseError, "Bitvavo /ticker/price did not return a list" unless rows.is_a?(Array)

      rows.each_with_object({}) do |row, index|
        next unless row.is_a?(Hash) && row["market"].is_a?(String)

        index[row["market"]] = row["price"]
      end
    end

    # A fully withdrawn coin can still need a fallback quote. Keep it
    # separate from the positions contributing to the current balance.
    def activity_tickers_eur(rows, assets, tickers)
      symbols = rows.filter_map do |row|
        case row["type"]
        when "deposit" then row["receivedCurrency"]
        when "withdrawal" then row["sentCurrency"]
        end
      end

      (symbols.uniq - assets.pluck(:symbol) - [ CASH_CURRENCY ]).each_with_object({}) do |symbol, prices|
        next unless symbol.is_a?(String)
        price = usable_price(tickers["#{symbol}-#{CASH_CURRENCY}"])
        prices[symbol] = decimal_string(price) if price
      end
    end

    # Returns [cash_eur, assets], assets sorted by symbol and without EUR.
    def build_assets(balance_amounts, staking_amounts, tickers)
      symbols = (balance_amounts.keys + staking_amounts.keys).uniq.sort
      cash_eur = 0.to_d

      assets = symbols.filter_map do |symbol|
        available = balance_amounts.dig(symbol, :available) || 0.to_d
        in_order = balance_amounts.dig(symbol, :in_order) || 0.to_d
        staked = staking_amounts[symbol]
        total = available + in_order + staked

        if symbol == CASH_CURRENCY
          cash_eur = total
          next
        end
        next if total.zero?

        price_eur, price_status, price_source = price_for(symbol, tickers)
        {
          symbol: symbol,
          available: available,
          in_order: in_order,
          staked: staked,
          total: total,
          price_eur: price_eur,
          value_eur: price_eur ? (total * price_eur).round(2) : 0.to_d,
          price_status: price_status,
          price_source: price_source
        }
      end

      [ cash_eur, assets ]
    end

    # Bitvavo's own <SYMBOL>-EUR ticker; otherwise the security's latest
    # stored price, marked stale; otherwise missing.
    def price_for(symbol, tickers)
      ticker_price = usable_price(tickers["#{symbol}-#{CASH_CURRENCY}"])
      return [ ticker_price, "exact", "bitvavo_ticker" ] if ticker_price

      stored_price = stored_price_eur(symbol)
      return [ stored_price, "stale", "stored_price" ] if stored_price

      [ nil, "missing", nil ]
    end

    def usable_price(raw)
      price = Provider::Bitvavo.parse_decimal(raw)
      price if price&.positive?
    rescue Provider::Bitvavo::ApiError
      nil
    end

    # Stored prices are in the listing's currency (USD for the shared crypto
    # provider), converted to EUR at the price's own date.
    def stored_price_eur(symbol)
      security = BitvavoAccount::SecurityResolver.resolve(symbol)
      price = security&.prices&.order(date: :desc)&.first
      return nil if price.nil? || !price.price.to_d.positive?
      return price.price.to_d if price.currency == CASH_CURRENCY

      rate = ExchangeRate.find_or_fetch_rate(from: price.currency, to: CASH_CURRENCY, date: price.date)
      numeric_rate = rate&.rate&.to_d
      return nil unless numeric_rate&.finite? && numeric_rate.positive?

      price.price.to_d * numeric_rate
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error", level: "warn", source: self.class.name,
        message: "Failed to look up a stored Bitvavo price", provider_key: "bitvavo",
        family: bitvavo_item.family, account_provider: existing_account&.account_provider,
        metadata: { bitvavo_item_id: bitvavo_item.id, symbol: symbol, error_class: e.class.name }
      )
      nil
    end

    def serialize_asset(asset)
      {
        "symbol" => asset[:symbol],
        "available" => decimal_string(asset[:available]),
        "in_order" => decimal_string(asset[:in_order]),
        "staked" => decimal_string(asset[:staked]),
        "total" => decimal_string(asset[:total]),
        "price_eur" => asset[:price_eur] && decimal_string(asset[:price_eur]),
        "value_eur" => decimal_string(asset[:value_eur]),
        "price_status" => asset[:price_status],
        "price_source" => asset[:price_source]
      }
    end

    def decimal_string(value)
      value.to_d.to_s("F")
    end

    def upsert_bitvavo_account(raw_payload:, history:, total_eur:, assets:, staking_status:)
      account = existing_account || bitvavo_item.bitvavo_accounts.build(account_id: ACCOUNT_ID)
      account.assign_attributes(
        name: bitvavo_item.institution_name.presence || "Bitvavo",
        account_type: ACCOUNT_ID,
        currency: CASH_CURRENCY,
        current_balance: total_eur,
        institution_metadata: institution_metadata(assets),
        raw_payload: raw_payload,
        raw_transactions_payload: history,
        extra: account.extra.to_h.deep_merge("bitvavo" => {
          "missing_prices" => symbols_with(assets, "missing"),
          "stale_prices" => symbols_with(assets, "stale"),
          "staking_carried_forward" => staking_status == "carried_forward"
        })
      )
      account.save!
      account
    end

    # Once per symbol that lost its price, not on every sync while it has none.
    def capture_new_missing_prices(missing)
      previously_missing = Array(existing_account&.extra.to_h.dig("bitvavo", "missing_prices"))
      newly_missing = missing - previously_missing
      return if newly_missing.empty?

      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "warn",
        message: "No Bitvavo ticker or stored price for #{newly_missing.join(", ")}; left out of the balance",
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_item.family,
        account_provider: existing_account&.account_provider,
        metadata: { bitvavo_item_id: bitvavo_item.id, bitvavo_account_id: existing_account&.id, symbols: newly_missing }
      )
    end

    def symbols_with(assets, price_status)
      assets.select { |asset| asset[:price_status] == price_status }.map { |asset| asset[:symbol] }
    end

    def institution_metadata(assets)
      {
        "name" => "Bitvavo",
        "domain" => "bitvavo.com",
        "url" => "https://bitvavo.com",
        "color" => BitvavoItem::BRAND_COLOR,
        "asset_count" => assets.size,
        "assets" => assets.map { |asset| asset[:symbol] }
      }
    end
end
