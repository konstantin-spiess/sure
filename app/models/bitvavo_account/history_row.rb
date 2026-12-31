# frozen_string_literal: true

# Infer direction from the legs. Bitvavo's API example labels a purchase in EUR as a sell.
class BitvavoAccount::HistoryRow
  NEVER_POSTED = %w[loan manually_assigned manually_assigned_bitvavo transfer internal_transfer].freeze
  DEPOSIT_TYPES = %w[deposit withdrawal_cancelled external_transferred_funds].freeze
  REWARD_TYPES = %w[staking fixed_staking].freeze
  CREDIT_TYPES = %w[rebate affiliate distribution].freeze
  KNOWN_TYPES = (%w[buy sell withdrawal convert_buy convert_sell] + DEPOSIT_TYPES + REWARD_TYPES + CREDIT_TYPES).freeze
  METADATA_FIELDS = %w[transactionId type executedAt sentAmount sentCurrency receivedAmount receivedCurrency
                       feesAmount feesCurrency priceAmount priceCurrency].freeze

  attr_reader :raw, :type, :date, :sent, :received, :fee_currency, :fee, :sent_amount, :received_amount, :price, :action

  def self.never_posted_type?(type)
    NEVER_POSTED.include?(type) || type.start_with?("margin_loan_")
  end

  # Ticker selection can skip a malformed row. The activity processor reports
  # the failure when it processes the stored history.
  def self.parse(raw)
    new(raw)
  rescue StandardError => error
    yield error if block_given?
    nil
  end

  def initialize(raw)
    @raw = raw
    @type = raw.fetch("type")
    raise ArgumentError, "Invalid Bitvavo activity type" unless @type.is_a?(String) && @type.present?

    @sent, @sent_amount = leg("sent")
    @received, @received_amount = leg("received")
    @fee_currency, @fee = leg("fees")
    return if never_posted?

    @date = Time.iso8601(raw.fetch("executedAt")).in_time_zone.to_date
    @price = Provider::Bitvavo.parse_decimal(raw["priceAmount"])
    @action = classify
  end

  def id
    raw.fetch("transactionId")
  end

  def external_id
    "bitvavo_#{id}"
  end

  def known_type?
    KNOWN_TYPES.include?(type)
  end

  def swap?
    %i[buy sell].include?(action)
  end

  def conversion?
    action == :conversion
  end

  def trade_ids
    @trade_ids ||= conversion? ? [ "#{external_id}_out", "#{external_id}_in" ] : [ external_id ]
  end

  def fee_id
    "#{external_id}_fee" if fee_currency == "EUR" && !swap? && !conversion?
  end

  # priceAmount is per unit. The type can identify the priced side, but
  # the currencies alone determine which position increases or decreases.
  def conversion_value_eur
    return unless price&.positive? && raw["priceCurrency"] == "EUR"

    case type
    when "buy", "convert_buy" then price * received_amount
    when "sell", "convert_sell" then price * sent_amount
    end
  end

  def symbol
    return unless action
    outgoing? ? sent : received
  end

  def quantity
    outgoing? ? -sent_amount : received_amount
  end

  def trade?
    action && symbol != "EUR"
  end

  def coin_movement?
    trade? && !swap? && !conversion?
  end

  def fee_in(currency)
    fee_currency == currency ? fee : 0
  end

  def net_quantity(asset = symbol)
    return -sent_amount - fee_in(asset) if asset == sent

    net = received_amount - fee_in(asset)
    raise ArgumentError, "Fee consumes Bitvavo acquisition" unless net.positive?
    net
  end

  def cash_leg
    action == :buy ? sent_amount : received_amount
  end

  def unit_price
    return price if price&.positive? && raw["priceCurrency"] == "EUR"
    cash_leg / quantity.abs
  end

  def trade_amount
    amount = action == :buy ? cash_leg : -cash_leg
    fee_currency == "EUR" ? amount + separate_fee : amount
  end

  # A fee paid in units changes net_quantity, not cash. Sure adds its EUR
  # value to acquisition cost and deducts it from disposal proceeds.
  def trade_fee_eur
    fee_currency == symbol ? fee * unit_price : fee
  end

  # Compare reported cash to both readings. At the tolerance boundary, a
  # tiny fee can fit both. Only an unambiguous or exact match is evidence.
  def fee_treatment
    return :separate unless swap? && fee_currency == "EUR"
    return :assumed unless price&.positive? && raw["priceCurrency"] == "EUR"

    gross = quantity.abs * price
    tolerance = [ gross * BigDecimal("0.0002"), BigDecimal("0.011") ].max
    separate = (cash_leg - gross).abs
    included = (cash_leg - gross - (action == :buy ? fee : -fee)).abs
    return :included if included.zero? || (included <= tolerance && separate > tolerance)
    return :separate if separate.zero? || (separate <= tolerance && included > tolerance)
    :assumed
  end

  def separate_fee
    fee_treatment == :included ? 0 : fee
  end

  def entry_extra
    { "bitvavo" => raw.slice(*METADATA_FIELDS).transform_keys(&:underscore) }
  end

  private
    def classify
      # A fee in a third asset would need another coin entry to represent its units.
      return if fee_currency && ![ "EUR", sent, received ].include?(fee_currency)
      return :buy if sent == "EUR" && received && received != "EUR"
      return :sell if received == "EUR" && sent && sent != "EUR"
      return :conversion if sent && received && sent != received
      return :withdrawal if type == "withdrawal" && sent && !received
      return unless received && !sent

      return :deposit if DEPOSIT_TYPES.include?(type)
      return :staking_reward if REWARD_TYPES.include?(type) && received != "EUR" && fee.zero?
      :credit if CREDIT_TYPES.include?(type) || !known_type?
    end

    def outgoing?
      %i[sell withdrawal].include?(action)
    end

    def never_posted?
      self.class.never_posted_type?(type)
    end

    def leg(prefix)
      currency = raw["#{prefix}Currency"]
      value = Provider::Bitvavo.parse_decimal(raw["#{prefix}Amount"])
      return [ nil, 0.to_d ] if currency.nil? && value.nil?
      unless currency.is_a?(String) && currency.present? && value && !value.negative?
        raise ArgumentError, "Incomplete Bitvavo history leg"
      end
      [ (currency if value.positive?), value ]
    rescue ArgumentError, Provider::Bitvavo::ApiError
      # For excluded types only the usable legs matter, for diagnostic replay.
      raise unless never_posted?
      [ nil, 0.to_d ]
    end
end
