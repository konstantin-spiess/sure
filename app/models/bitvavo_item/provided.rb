# frozen_string_literal: true

module BitvavoItem::Provided
  extend ActiveSupport::Concern

  # A client for this connection's key, or nil until both credentials are set.
  # The client tracks Bitvavo's rate-limit budget per instance, so build one
  # per sync and reuse it for every request in that sync.
  def bitvavo_provider
    return nil unless credentials_configured?

    Provider::Bitvavo.new(api_key: api_key.to_s.strip, api_secret: api_secret.to_s.strip)
  end
end
