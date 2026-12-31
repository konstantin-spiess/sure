# frozen_string_literal: true

module BitvavoItem::Unlinking
  extend ActiveSupport::Concern

  def disconnect
    return :unlink_failed if unlink_all!.any? { |result| result[:error].present? }
    return :scheduled unless destroy_later == false

    capture_disconnect_failure
    :enqueue_failed
  rescue StandardError => e
    capture_disconnect_failure(e)
    :enqueue_failed
  end

  # Detaches every Sure account from this connection. The accounts, their
  # holdings and entries stay; holdings only lose their provider link.
  def unlink_all!(dry_run: false)
    results = []
    links_by_provider_id = AccountProvider
      .where(provider_type: BitvavoAccount.name, provider_id: bitvavo_accounts.select(:id))
      .group_by { |link| link.provider_id.to_s }

    bitvavo_accounts.find_each do |provider_account|
      links = links_by_provider_id[provider_account.id.to_s] || []
      link_ids = links.map(&:id)
      result = {
        provider_account_id: provider_account.id,
        name: provider_account.name,
        provider_link_ids: link_ids
      }
      results << result

      next if dry_run

      begin
        ActiveRecord::Base.transaction do
          Holding.where(account_provider_id: link_ids).update_all(account_provider_id: nil) if link_ids.any?
          links.each(&:destroy!)
        end
      rescue StandardError => e
        DebugLogEntry.capture(
          category: "provider_sync_error", level: "error", source: self.class.name,
          message: "Failed to unlink Bitvavo account", provider_key: "bitvavo", family: family,
          account_provider: links.first,
          metadata: { bitvavo_item_id: id, bitvavo_account_id: provider_account.id, error_class: e.class.name }
        )
        result[:error] = e.message
      end
    end

    results
  end

  private
    def capture_disconnect_failure(error = nil)
      DebugLogEntry.capture(
        category: "provider_sync_error", level: "error", source: self.class.name,
        message: "Failed to schedule Bitvavo connection deletion", provider_key: "bitvavo", family: family,
        metadata: { bitvavo_item_id: id, error_class: error&.class&.name }
      )
    end
end
