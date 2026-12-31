# frozen_string_literal: true

class BitvavoAccount::ActivityProcessor
  ExistingEntry = Data.define(:date, :created_at, :price_missing, :transaction_id)
  class TradeOrderError < StandardError; end
  class ExternalIdConflict < StandardError; end

  def initialize(bitvavo_account)
    @provider_account = bitvavo_account
    @account = bitvavo_account.current_account
    @failures = []
    @unposted = Hash.new(0)
    @replayed = Hash.new(0.to_d)
    @securities = {}
    @quotes = {}
    @rates = {}
    @missing_conversion_values = Hash.new(0)
    @metadata = bitvavo_account.extra.to_h.fetch("bitvavo", {})
    @unknown_types = Array(@metadata["unknown_types"]).to_set
  end

  def process
    # Older snapshots can contain balances without a transaction history.
    history = @provider_account.raw_transactions_payload&.dig("history")
    return [] unless history && @account

    preload_entries
    rows = history.filter_map do |raw|
      BitvavoAccount::HistoryRow.parse(raw) { |error| record_failure(raw, error) }
    end
    rows = bookable_rows(rows)
    @backfill_times = backfill_times(rows)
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
        .pluck(:external_id, :date, :created_at, Arel.sql("trades.extra -> 'bitvavo' ->> 'price_missing'"),
          Arel.sql("COALESCE(trades.extra, transactions.extra) -> 'bitvavo' ->> 'transaction_id'"))
        .to_h { |id, date, created_at, missing, owner| [ id, ExistingEntry.new(date, created_at, missing == "true", owner) ] }
    end

    def bookable_rows(rows)
      # Reserve ordinary ids before assigning generated legs or fees,
      # regardless of execution order.
      ordinary_ids = Set.new
      rows.each do |row|
        ordinary_ids << row.external_id if row.action && !row.conversion? && row.id.end_with?("_in", "_out", "_fee")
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
      unless row.conversion?
        owner = @existing[row.external_id]&.transaction_id
        return true if owner && owner != row.id
        return false unless row.fee_id
      end

      generated_ids = row.conversion? ? row.trade_ids : [ row.fee_id ]
      generated_ids.any? do |id|
        existing = @existing[id]
        existing ? existing.transaction_id != row.id : ordinary_ids.include?(id)
      end
    end

    # History arrives in execution order, but Sure replays same-day trades
    # by Entry.created_at. Fit late arrivals between their existing neighbors
    # without rewriting either neighbor. New trades at the end use Rails' clock.
    def backfill_times(rows)
      times = {}
      return times if @existing.empty?

      rows.select(&:trade?).chunk(&:date).each do |date, trades|
        previous = nil
        pending = []
        trades.flat_map(&:trade_ids).each do |id|
          existing = @existing[id]
          unless existing
            pending << id
            next
          end
          next unless existing.date == date

          if pending.any?
            space_backfills(times, pending, previous, existing.created_at)
            pending.clear
          end
          previous = existing.created_at
        end
      end
      times
    end

    def space_backfills(times, ids, earlier, later)
      # PostgreSQL stores microseconds. If there is no distinct slot, fail
      # the affected rows instead of silently assigning the wrong tax lots.
      step = Rational(1, 1000)
      step = [ step, (later.to_r - earlier.to_r) / (ids.size + 1) ].min if earlier
      ids.reverse_each.with_index(1) do |id, index|
        times[id] = step >= Rational(1, 1_000_000) ? (later - step * index).floor(6) : nil
      end
    end

    def warm_prices(rows)
      spans = {}
      rows.each do |row|
        symbol = price_symbol(row)
        next unless symbol

        first, last = spans.fetch(symbol, [ row.date, row.date ])
        spans[symbol] = [ [ first, row.date ].min, [ last, row.date ].max ]
      end
      spans.each do |symbol, (first, last)|
        security(symbol).import_provider_prices(start_date: first, end_date: last)
      rescue StandardError => e
        capture("Could not warm Bitvavo activity prices", symbol: symbol, error_class: e.class.name)
      end
    end

    def price_symbol(row)
      if row.conversion?
        row.sent unless row.conversion_value_eur || row.trade_ids.any? { |id| @existing.key?(id) }
      elsif row.coin_movement?
        existing = @existing[row.external_id]
        row.symbol unless existing && !existing.price_missing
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
      if row.conversion?
        return if row.trade_ids.all? { |leg| @existing.key?(leg) }
        value = conversion_value(row)
        unless value&.positive?
          @unposted[row.type] += 1
          @missing_conversion_values[[ row.sent, row.date ]] += 1
          return
        end
      elsif (existing = @existing[id])
        heal_price(id) if existing.price_missing
        book_fee(row)
        return
      end

      Entry.transaction(requires_new: true) do
        if row.conversion?
          book_conversion(row, value)
        elsif row.swap?
          book_swap(row, id)
        elsif row.coin_movement?
          book_coin_movement(row, id)
        else
          book_cash_movement(row, id)
        end
        book_fee(row)
      end
      if !row.known_type? && @unknown_types.add?(row.type)
        capture("Booked unfamiliar Bitvavo activity by shape", transaction_id: row.id, type: row.type)
      end
    end

    def conversion_value(row)
      # If a single leg survived, restore its counterpart at the same value
      # even if the historical quote has since changed.
      if (id = row.trade_ids.find { |leg| @existing.key?(leg) })
        entry = @account.entries.find_by!(source: "bitvavo", external_id: id)
        return unless entry.trade? && entry.currency == "EUR" && entry.date == row.date
        purchase = id == row.trade_ids.last
        principal = purchase ? entry.amount : -entry.amount + (row.fee_currency == "EUR" ? entry.entryable.fee : 0)
        # Cash has four decimal places, prices have ten. Recover the finer
        # value only when it reproduces the surviving cash entry exactly.
        value = entry.entryable.price.to_d * (purchase ? row.received_amount : row.sent_amount)
        return value if value.positive? && value.round(4) == principal
        return principal
      end

      value = row.conversion_value_eur
      return value if value

      quote = historical_quote(security(row.sent), row.date)
      convert_price(quote.price * row.sent_amount, quote.currency, "EUR", row.date) if quote
    end

    def book_conversion(row, value)
      out_id, in_id = row.trade_ids
      sell_price = value / row.sent_amount
      buy_price = value / row.received_amount
      # Round the common principal and the cash fee independently at storage
      # precision so the two entries always net to exactly the recorded fee.
      principal = value.round(4)
      cash_fee = row.fee_in("EUR").round(4)
      if row.fee_currency && row.fee_currency != "EUR"
        capture("Assumed separate Bitvavo trade fee", transaction_id: row.id, type: row.type)
      end

      unless @existing.key?(out_id)
        create_trade(row, out_id, action: :sell, symbol: row.sent,
          price: sell_price, amount: -principal + cash_fee, currency: "EUR", fee: cash_fee + row.fee_in(row.sent) * sell_price)
      end
      unless @existing.key?(in_id)
        create_trade(row, in_id, action: :buy, symbol: row.received,
          price: buy_price, amount: principal, currency: "EUR", fee: row.fee_in(row.received) * buy_price)
      end
    end

    def book_swap(row, id)
      if row.fee_treatment == :assumed || row.fee_currency == row.symbol
        capture("Assumed separate Bitvavo trade fee", transaction_id: row.id, type: row.type)
      end
      create_trade(row, id, price: row.unit_price, amount: row.trade_amount, currency: "EUR", fee: row.trade_fee_eur)
    end

    def book_cash_movement(row, id)
      kind, label = case row.action
      when :deposit then [ "funds_movement", "Contribution" ]
      when :withdrawal then [ "funds_movement", "Withdrawal" ]
      when :credit then [ "standard", nil ]
      end
      create_entry(row, id, amount: -row.quantity, currency: "EUR", name: name(row.action, row.quantity, "EUR"),
        entryable: Transaction.new(kind: kind, investment_activity_label: label, extra: row.entry_extra))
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
      label = %i[staking_reward credit].include?(row.action) ? "Dividend" : Trade::TRANSFER_LABEL
      create_trade(row, id, label: label, price: price,
        amount: 0, currency: currency, extra: extra)
    end

    def create_trade(row, id, price:, amount:, currency:, fee: 0, extra: row.entry_extra,
                     action: row.action, symbol: row.symbol, label: action.to_s.capitalize)
      quantity = row.net_quantity(symbol)
      trade = Trade.new(security: security(symbol), qty: quantity, price: price, fee: fee, currency: currency,
        investment_activity_label: label, extra: extra)
      create_entry(row, id, amount: amount, currency: currency, name: name(action, quantity, symbol), entryable: trade)
    end

    def create_entry(row, id, **attributes)
      if @backfill_times.key?(id)
        attributes[:created_at] = @backfill_times.fetch(id) || raise(TradeOrderError, "No space between Bitvavo trades")
      end
      @account.entries.create!(source: "bitvavo", external_id: id, date: row.date, **attributes)
    end

    def name(action, quantity, symbol)
      number = quantity.abs.round(8).to_s("F").sub(/\.?0+\z/, "")
      "#{action.to_s.humanize} #{number} #{symbol}"
    end

    def historical_quote(security, date)
      key = [ security.id, date ]
      @quotes.fetch(key) do
        @quotes[key] = security.prices.where("price > 0").find_by(date: date, carried_forward: false, provisional: false)
      end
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
      return price if from == to

      key = [ from, to, date ]
      rate = @rates.fetch(key) { @rates[key] = exchange_rate(from, to, date) }
      price * rate if rate
    end

    def exchange_rate(from, to, date)
      Money.new(1, from).exchange_to(to, date: date).amount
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
      @missing_conversion_values.each do |(symbol, date), count|
        capture("Missing Bitvavo conversion value", symbol: symbol, date: date.iso8601, count: count)
      end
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
