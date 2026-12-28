# frozen_string_literal: true

class BitvavoAccount::ActivityProcessor
  ExistingEntry = Data.define(:price_missing, :transaction_id)
  class ExternalIdConflict < StandardError; end

  def initialize(bitvavo_account)
    @provider_account = bitvavo_account
    @account = bitvavo_account.current_account
    @failures = []
    @unposted = Hash.new(0)
    @replayed = Hash.new(0.to_d)
    @securities = {}
    @metadata = bitvavo_account.extra.to_h.fetch("bitvavo", {})
    @unknown_types = Array(@metadata["unknown_types"]).to_set
  end

  def process
    # Connections discovered before history was introduced have only balances.
    history = @provider_account.raw_transactions_payload&.dig("history")
    return [] unless history && @account

    preload_entries
    rows = history.filter_map do |raw|
      BitvavoAccount::HistoryRow.new(raw)
    rescue StandardError => e
      record_failure(raw, e)
      nil
    end
    rows = bookable_rows(rows)
    warm_prices(rows)
    rows.each do |row|
      book(row)
    rescue StandardError => e
      record_failure(row.raw, e)
    end
    save_diagnostics
    @failures
  end

  private
    # Fees are Transactions, so both types must supply the original provider id.
    def preload_entries
      @existing = @account.entries.where(source: "bitvavo").where("starts_with(entries.external_id, 'bitvavo_')")
        .joins("LEFT JOIN trades ON entries.entryable_type = 'Trade' AND trades.id = entries.entryable_id")
        .joins("LEFT JOIN transactions ON entries.entryable_type = 'Transaction' AND transactions.id = entries.entryable_id")
        .pluck(:external_id, Arel.sql("trades.extra -> 'bitvavo' ->> 'price_missing'"),
          Arel.sql("COALESCE(trades.extra, transactions.extra) -> 'bitvavo' ->> 'transaction_id'"))
        .to_h { |id, missing, owner| [ id, ExistingEntry.new(missing == "true", owner) ] }
    end

    def bookable_rows(rows)
      # Reserve ordinary ids before assigning generated fees,
      # regardless of execution order.
      ordinary_ids = Set.new
      rows.each do |row|
        ordinary_ids << row.external_id if row.action && row.id.end_with?("_fee")
      end
      rows.select do |row|
        replay(row)
        unless row.action
          @unposted[row.type] += 1
          next false
        end

        raise ExternalIdConflict if external_id_conflict?(row, ordinary_ids)
        true
      rescue StandardError => e
        record_failure(row.raw, e)
        false
      end
    end

    def external_id_conflict?(row, ordinary_ids)
      owner = @existing[row.external_id]&.transaction_id
      return true if owner && owner != row.id
      return false unless row.fee_id

      existing = @existing[row.fee_id]
      existing ? existing.transaction_id != row.id : ordinary_ids.include?(row.fee_id)
    end

    def warm_prices(rows)
      spans = {}
      rows.each do |row|
        next unless %i[deposit withdrawal].include?(row.action) && row.symbol != "EUR"
        id = row.external_id
        next if @existing.key?(id) && !@existing[id].price_missing

        first, last = spans.fetch(row.symbol, [ row.date, row.date ])
        spans[row.symbol] = [ [ first, row.date ].min, [ last, row.date ].max ]
      end
      spans.each do |symbol, (first, last)|
        security(symbol).import_provider_prices(start_date: first, end_date: last)
      rescue StandardError => e
        capture("Could not warm Bitvavo activity prices", symbol: symbol, error_class: e.class.name)
      end
    end

    def security(symbol)
      @securities[symbol] ||= begin
        original = BitvavoAccount::SecurityResolver.resolve(symbol) || raise(ArgumentError, "Unknown Bitvavo asset")
        holding = latest_positions[original.id]
        holding&.security_locked? ? holding.security : original
      end
    end

    # Remapping moves old trades too. Follow the latest provider position
    # even when this sync just closed it with a zero holding.
    def latest_positions
      @latest_positions ||= @account.holdings.where(account_provider: @provider_account.account_provider)
        .where.not(provider_security_id: nil)
        .select("DISTINCT ON (provider_security_id) holdings.*")
        .order(:provider_security_id, date: :desc, id: :desc)
        .preload(:security).index_by(&:provider_security_id)
    end

    def book(row)
      id = row.external_id
      if (existing = @existing[id])
        heal_price(id) if existing.price_missing
        book_fee(row)
        return
      end

      Entry.transaction(requires_new: true) do
        if row.swap?
          book_swap(row, id)
        elsif row.symbol == "EUR"
          book_cash_movement(row, id)
        else
          book_coin_movement(row, id)
        end
        book_fee(row)
      end
      if !BitvavoAccount::HistoryRow::CORE_TYPES.include?(row.type) && @unknown_types.add?(row.type)
        capture("Booked unfamiliar Bitvavo activity by shape", transaction_id: row.id, type: row.type)
      end
    end

    def book_swap(row, id)
      if row.fee_treatment == :assumed || row.fee_currency == row.symbol
        capture("Assumed separate Bitvavo trade fee", transaction_id: row.id, type: row.type)
      end
      create_trade(row, id, label: row.action.to_s.capitalize, quantity: row.net_quantity,
        price: row.unit_price, amount: row.trade_amount, currency: "EUR", fee: row.trade_fee_eur)
    end

    def book_cash_movement(row, id)
      label = row.action == :deposit ? "Contribution" : "Withdrawal"
      create_entry(row, id, amount: -row.quantity, currency: "EUR", name: name(row.action, row.quantity, "EUR"),
        entryable: Transaction.new(kind: "funds_movement", investment_activity_label: label, extra: row.entry_extra))
    end

    def book_fee(row)
      id = row.fee_id
      return unless id && !@existing.key?(id)

      create_entry(row, id, amount: row.fee, currency: "EUR", name: name(:fee, row.fee, "EUR"),
        entryable: Transaction.new(kind: "standard", investment_activity_label: "Fee", extra: row.entry_extra))
    end

    def book_coin_movement(row, id)
      currency = @provider_account.bitvavo_item.family.currency
      quote = historical_quote(security(row.symbol), row.date)
      price = convert_price(quote.price, quote.currency, currency, row.date) if quote
      extra = row.entry_extra
      unless price
        price = spot_price(row.symbol, currency) || 0
        extra["bitvavo"]["price_missing"] = true
        capture("Missing historical Bitvavo activity price", transaction_id: row.id, symbol: row.symbol) unless quote
      end
      create_trade(row, id, label: "Transfer", quantity: row.net_quantity, price: price,
        amount: 0, currency: currency, extra: extra)
    end

    def create_trade(row, id, label:, quantity:, price:, amount:, currency:, fee: 0, extra: row.entry_extra)
      raise ArgumentError, "Fee consumes Bitvavo acquisition" if row.quantity.positive? && !quantity.positive?

      trade = Trade.new(security: security(row.symbol), qty: quantity, price: price, fee: fee, currency: currency,
        investment_activity_label: label, extra: extra)
      create_entry(row, id, amount: amount, currency: currency, name: name(row.action, quantity, row.symbol), entryable: trade)
    end

    def create_entry(row, id, **attributes)
      @account.entries.create!(source: "bitvavo", external_id: id, date: row.date, **attributes)
    end

    def name(action, quantity, symbol)
      number = quantity.abs.round(8).to_s("F").sub(/\.?0+\z/, "")
      "#{action.capitalize} #{number} #{symbol}"
    end

    def historical_quote(security, date)
      security.prices.where("price > 0").find_by(date: date, carried_forward: false, provisional: false)
    end

    def spot_price(symbol, currency)
      @assets ||= @provider_account.raw_payload.fetch("assets").index_by { |asset| asset["symbol"] }
      asset = @assets[symbol]
      ticker = if asset && asset["price_source"] == "bitvavo_ticker"
        asset.fetch("price_eur")
      else
        @provider_account.raw_payload.dig("activity_tickers_eur", symbol)
      end
      convert_price(BigDecimal(ticker), "EUR", currency, Date.current) if ticker
    end

    def convert_price(price, from, to, date)
      Money.new(price, from).exchange_to(to, date: date).amount
    rescue Money::ConversionError => error
      capture("Missing Bitvavo activity exchange rate", from_currency: from, to_currency: to,
        date: date.iso8601, error_class: error.class.name)
      nil
    end

    def heal_price(id)
      Entry.transaction do
        entry = @account.entries.lock.find_by!(source: "bitvavo", external_id: id)
        next if entry.protected_from_sync?
        trade = entry.entryable
        next unless trade.extra.dig("bitvavo", "price_missing")

        quote = historical_quote(trade.security, entry.date)
        next unless quote

        price = convert_price(quote.price, quote.currency, trade.currency, entry.date)
        next unless price

        extra = trade.extra.deep_dup
        extra.fetch("bitvavo").delete("price_missing")
        trade.update!(price: price, extra: extra)
      end
    end

    def replay(row)
      fee = row.separate_fee
      @replayed[row.received] += row.received_amount if row.received
      @replayed[row.sent] -= row.sent_amount if row.sent
      @replayed[row.fee_currency] -= fee if row.fee_currency
    end

    def history_mismatches
      snapshot = @provider_account.raw_payload
      balances = snapshot.fetch("assets").to_h { |asset| [ asset.fetch("symbol"), BigDecimal(asset.fetch("total")) ] }
      balances["EUR"] = BigDecimal(snapshot.fetch("cash_eur"))
      (@replayed.keys | balances.keys).sort.filter_map do |symbol|
        difference = @replayed[symbol] - balances.fetch(symbol, 0)
        tolerance = symbol == "EUR" ? BigDecimal("0.01") : BigDecimal("1e-8")
        { "asset" => symbol, "difference" => difference.to_s("F") } if difference.abs > tolerance
      end
    end

    def save_diagnostics
      mismatches = begin
        history_mismatches
      rescue KeyError, TypeError, ArgumentError => error
        capture("Could not compare Bitvavo history with the snapshot", error_class: error.class.name)
        nil
      end
      if mismatches.present? && mismatches != @metadata["history_mismatches"]
        capture("Bitvavo history differs from balance snapshot", assets: mismatches.pluck("asset"))
      end
      @unposted.each do |type, count|
        capture("Unposted Bitvavo activity", type: type, count: count) if @metadata.dig("unposted", type) != count
      end
      diagnostics = { "unposted" => @unposted, "unknown_types" => @unknown_types.to_a }
      diagnostics["history_mismatches"] = mismatches if mismatches
      # Replace counts so a type that now posts disappears from the previous sync's tally.
      @provider_account.with_lock do
        extra = @provider_account.extra.to_h
        @provider_account.update!(extra: extra.merge("bitvavo" => extra.fetch("bitvavo", {}).merge(diagnostics)))
      end
    end

    def record_failure(raw, error)
      metadata = { kind: "activity", error_class: error.class.name }
      metadata[:transaction_id] = raw["transactionId"] if raw["transactionId"].is_a?(String)
      metadata[:type] = raw["type"] if raw["type"].is_a?(String)
      capture("Failed to process Bitvavo activity", level: "error", **metadata)
      @failures << metadata
    end

    def capture(message, level: "warn", **metadata)
      DebugLogEntry.capture(category: "provider_sync_error", level: level, source: self.class.name,
        message: message, provider_key: "bitvavo", family: @provider_account.bitvavo_item.family,
        account_provider: @provider_account.account_provider, metadata: metadata.merge(bitvavo_account_id: @provider_account.id))
    end
end
