# frozen_string_literal: true

# Converts the EUR figures Bitvavo reports into the family currency. With no
# usable rate it raises: writing a EUR figure under another currency would be
# wrong by the whole rate.
module BitvavoAccount::EurConverter
  class ConversionUnavailableError < StandardError; end

  private

    # Returns [converted, stale, rate_date]. stale is true when the nearest
    # rate is from another date than `date`; rate_date is the rate's own date,
    # nil when no conversion was needed.
    def convert_from_eur(amount, date: Date.current)
      amount = amount.to_d
      target = target_currency.presence || "EUR"
      return [ amount, false, nil ] if target == "EUR"

      rate = eur_rate(target, date)
      [ amount * rate.rate.to_d, rate.date != date, rate.date ]
    end

    def eur_rate(target, date)
      @eur_rates ||= {}
      @eur_rates[[ target, date ]] ||= begin
        rate = ExchangeRate.find_or_fetch_rate(from: "EUR", to: target, date: date)
        raise ConversionUnavailableError, "No EUR-#{target} exchange rate for #{date}" unless rate

        numeric_rate = rate.rate.to_d
        unless numeric_rate.finite? && numeric_rate.positive?
          raise ConversionUnavailableError, "EUR-#{target} exchange rate for #{date} is not usable"
        end

        rate
      rescue ConversionUnavailableError => e
        capture_conversion_failure(date, target, e)
        raise
      rescue StandardError => e
        capture_conversion_failure(date, target, e)
        raise ConversionUnavailableError, "EUR conversion failed: #{e.class.name}"
      end
    end

    def build_stale_extra(stale, rate_date, target_date)
      bitvavo_meta = if stale
        {
          "stale_rate" => true,
          "rate_date_used" => rate_date&.to_s,
          "rate_target_date" => target_date&.to_s
        }
      else
        { "stale_rate" => false }
      end

      { "bitvavo" => bitvavo_meta }
    end

    def capture_conversion_failure(date, target, error)
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "EUR conversion to #{target} unavailable: #{error.message}",
        source: self.class.name,
        provider_key: "bitvavo",
        family: bitvavo_account.bitvavo_item&.family,
        account_provider: bitvavo_account.account_provider,
        metadata: {
          bitvavo_account_id: bitvavo_account.id,
          date: date.to_s,
          target_currency: target,
          error_class: error.class.name
        }
      )
    end
end
