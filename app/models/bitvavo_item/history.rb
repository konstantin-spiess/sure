# frozen_string_literal: true

class BitvavoItem::History
  MAX_PAGES = 1000
  PAGE_SIZE = Provider::Bitvavo::MAX_HISTORY_ITEMS
  InvalidPage = BitvavoItem::Importer::MalformedResponseError

  def initialize(item, provider, account)
    @item, @provider, @account = item, provider, account
  end

  def fetch
    now = Time.current
    from = @item.sync_start_date&.in_time_zone
    from_ms = from ? (from.to_r * 1000).to_i : 0
    to_ms = (now.to_r * 1000).to_i
    rows = {}
    page = 1
    total = nil
    loop do
      payload = @provider.account_history(from: from_ms, to: to_ms, page: page, max_items: PAGE_SIZE)
      validate!(payload, page, total)
      total = payload.fetch("totalPages")
      payload.fetch("items").each do |row|
        id = row.is_a?(Hash) && row["transactionId"]
        raise InvalidPage, "Bitvavo history row has no id" unless id.is_a?(String) && id.present?

        activity = stored_activity(row)
        if (previous = rows[id])
          raise InvalidPage, "Conflicting Bitvavo history rows for one transaction" unless previous == activity
          capture("Duplicate Bitvavo history row", transaction_id: id, page: page)
        else
          rows[id] = activity
        end
      end
      break if page >= total
      page += 1
    end

    # Malformed timestamps sort last, where the per-row processor reports them.
    history = rows.values.sort_by do |row|
      [ time_key(row["executedAt"]), row["transactionId"] ]
    end
    { "history" => history, "from_date_ms" => from_ms.to_s, "to_date_ms" => to_ms.to_s, "fetched_at" => now.iso8601 }
  rescue InvalidPage, Provider::Bitvavo::Error => error
    capture("Incomplete Bitvavo history page", page: page, error_class: error.class.name, reason: (error.message if error.is_a?(InvalidPage)))
    raise
  end

  private
    # Keep only documented booking fields. Nested values can contain private
    # references. Retain the id for diagnostics without booking a partial row.
    def stored_activity(row)
      activity = row.slice(*BitvavoAccount::HistoryRow::METADATA_FIELDS)
      activity.delete("type") unless activity["type"].is_a?(String)
      if activity.any? { |_, value| value.is_a?(Hash) || value.is_a?(Array) }
        return activity.slice("transactionId", "type")
      end
      activity
    end

    def time_key(timestamp)
      Time.iso8601(timestamp).to_r
    rescue ArgumentError, TypeError
      Float::INFINITY
    end

    def validate!(payload, page, expected_total)
      unless payload.is_a?(Hash) && payload["currentPage"] == page && payload["maxItems"] == PAGE_SIZE &&
          payload["items"].is_a?(Array) && payload["totalPages"].is_a?(Integer)
        raise InvalidPage, "Invalid Bitvavo history envelope"
      end
      total = payload.fetch("totalPages")
      count = payload.fetch("items").size
      raise InvalidPage, "Bitvavo history page cap exceeded" if total > MAX_PAGES
      return if total.zero? && page == 1 && count.zero?

      unless total >= page && (!expected_total || total == expected_total) && count <= PAGE_SIZE &&
          (page == total || count == PAGE_SIZE) && (page == 1 || count.positive?)
        raise InvalidPage, "Inconsistent Bitvavo history pagination"
      end
    end

    def capture(message, **metadata)
      DebugLogEntry.capture(category: "provider_sync_error", level: "warn", source: self.class.name,
        message: message, provider_key: "bitvavo", family: @item.family, account_provider: @account&.account_provider,
        metadata: metadata.merge(bitvavo_item_id: @item.id))
    end
end
