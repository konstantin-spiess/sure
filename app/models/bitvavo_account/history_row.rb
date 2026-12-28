# frozen_string_literal: true

# Amounts and directions come from the legs. Even Bitvavo's documented example
# calls an EUR-to-coin purchase a sell.
class BitvavoAccount::HistoryRow
  NEVER_POSTED = %w[loan manually_assigned manually_assigned_bitvavo transfer internal_transfer].freeze
  CREDIT_TYPES = %w[staking fixed_staking withdrawal_cancelled external_transferred_funds rebate affiliate distribution].freeze
  CORE_TYPES = %w[buy sell deposit withdrawal convert_buy convert_sell].freeze
  METADATA_FIELDS = %w[transactionId type executedAt sentAmount sentCurrency receivedAmount receivedCurrency
                       feesAmount feesCurrency priceAmount priceCurrency].freeze

  attr_reader :raw, :type, :date, :sent, :received, :fee_currency, :fee, :sent_amount, :received_amount, :price

  def self.never_posted_type?(type)
    NEVER_POSTED.include?(type) || type.start_with?("margin_loan_")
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
  end

  def id
    raw.fetch("transactionId")
  end

  def external_id
    "bitvavo_#{id}"
  end

  def fee_id
    "#{external_id}_fee" if fee_currency == "EUR" && !swap?
  end

  def action
    # A fee in a third asset would need another coin entry to represent its units.
    return if fee_currency && ![ "EUR", sent, received ].include?(fee_currency)
    return if never_posted? || type.start_with?("campaign_") || CREDIT_TYPES.include?(type)
    return :buy if sent == "EUR" && received && received != "EUR"
    return :sell if received == "EUR" && sent && sent != "EUR"
    return :deposit if type == "deposit" && received && !sent
    :withdrawal if type == "withdrawal" && sent && !received
  end

  def swap?
    %i[buy sell].include?(action)
  end

  def symbol
    case action
    when :buy, :deposit then received
    when :sell, :withdrawal then sent
    end
  end

  def quantity
    %i[buy deposit].include?(action) ? received_amount : -sent_amount
  end

  def net_quantity
    quantity - (fee_currency == symbol ? fee : 0)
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
