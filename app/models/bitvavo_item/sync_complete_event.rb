# frozen_string_literal: true

class BitvavoItem::SyncCompleteEvent
  def initialize(bitvavo_item)
    raise ArgumentError, "bitvavo_item is required" unless bitvavo_item.respond_to?(:family) && bitvavo_item.respond_to?(:id)

    @bitvavo_item = bitvavo_item
  end

  def broadcast
    # Not the rendered card: it lists every account on the connection and a
    # broadcast has no viewer to filter for. The toast re-fetches the
    # page per viewer.
    @bitvavo_item.family.broadcast_sync_complete
  rescue StandardError => e
    Rails.logger.warn("BitvavoItem::SyncCompleteEvent failed for #{@bitvavo_item.id}: #{e.class}")
  end
end
