# frozen_string_literal: true

module Family::BitvavoConnectable
  extend ActiveSupport::Concern

  included do
    has_many :bitvavo_items, dependent: :destroy
  end

  def can_connect_bitvavo?
    true
  end

  def create_bitvavo_item!(api_key:, api_secret:, item_name: nil)
    item = bitvavo_items.create!(
      name: item_name || "Bitvavo",
      api_key: api_key,
      api_secret: api_secret
    )

    item.set_bitvavo_institution_defaults!
    item.sync_later
    item
  end

  def credentialed_bitvavo_items
    bitvavo_items.active.credentials_configured.ordered.select(&:credentials_configured?)
  end

  def resolve_bitvavo_item(id, items: credentialed_bitvavo_items)
    return items.find { |item| item.id.to_s == id.to_s } if id.present?

    items.first if items.one?
  end

  def has_bitvavo_credentials?
    bitvavo_items.active.any?(&:credentials_configured?)
  end
end
