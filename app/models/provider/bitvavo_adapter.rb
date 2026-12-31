# frozen_string_literal: true

class Provider::BitvavoAdapter < Provider::Base
  include Provider::Syncable
  include Provider::InstitutionMetadata

  Provider::Factory.register("BitvavoAccount", self)
  declares_connection key: "bitvavo", name: "Bitvavo", panel: true,
                      metadata: { region: "EU", kinds: %w[Crypto], maturity: :alpha, logo_text: "BV", logo_color: "#0051FF", domain: "bitvavo.com" },
                      lists: {
                        settings_page: %i[for_panel],
                        settings_panel: %i[for_panel],
                        accounts_index: %i[for_cards]
                      }

  def self.supported_account_types
    %w[Crypto]
  end

  def self.connection_configs(family:)
    return [] unless family.can_connect_bitvavo?

    bitvavo_items = family.credentialed_bitvavo_items
    return [ connection_config_for(nil) ] if bitvavo_items.empty?

    bitvavo_items.map { |bitvavo_item| connection_config_for(bitvavo_item) }
  end

  def self.build_provider(family: nil, bitvavo_item_id: nil)
    family&.resolve_bitvavo_item(bitvavo_item_id)&.bitvavo_provider
  end

  def provider_name
    "bitvavo"
  end

  def sync_path
    return unless item

    Rails.application.routes.url_helpers.sync_bitvavo_item_path(item)
  end

  def item
    provider_account.bitvavo_item
  end

  def can_delete_holdings?
    false
  end

  def institution_domain
    institution_metadata_value("domain")
  end

  def institution_name
    institution_metadata_value("name")
  end

  def institution_url
    institution_metadata_value("url")
  end

  def institution_color
    institution_metadata_value("color")
  end

  def self.connection_config_for(bitvavo_item)
    path_params = ->(extra = {}) do
      bitvavo_item.present? ? extra.merge(bitvavo_item_id: bitvavo_item.id) : extra
    end

    {
      key: bitvavo_item.present? ? "bitvavo_#{bitvavo_item.id}" : "bitvavo",
      name: bitvavo_item.present? ? I18n.t("bitvavo_items.provider_connection.name", name: bitvavo_item.name) : I18n.t("bitvavo_items.provider_connection.default_name"),
      description: bitvavo_item.present? ? I18n.t("bitvavo_items.provider_connection.description", name: bitvavo_item.name) : I18n.t("bitvavo_items.provider_connection.default_description"),
      can_connect: true,
      new_account_path: ->(accountable_type, return_to) {
        Rails.application.routes.url_helpers.select_accounts_bitvavo_items_path(
          path_params.call(accountable_type: accountable_type, return_to: return_to)
        )
      },
      existing_account_path: ->(account_id) {
        Rails.application.routes.url_helpers.select_existing_account_bitvavo_items_path(
          path_params.call(account_id: account_id)
        )
      }
    }
  end
  private_class_method :connection_config_for

  private

    def institution_metadata_value(key)
      metadata = provider_account.institution_metadata || {}
      metadata[key] || item&.public_send("institution_#{key}")
    end
end
