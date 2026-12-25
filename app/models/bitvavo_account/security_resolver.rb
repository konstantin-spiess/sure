# frozen_string_literal: true

# Resolves a Bitvavo symbol to its shared CRYPTO:<SYMBOL> security, so a coin
# held on Bitvavo, another exchange or on-chain is one security. Bitvavo's
# symbols are already canonical (BTC, ETH); only EUR, which is cash, is refused.
class BitvavoAccount::SecurityResolver
  def self.resolve(symbol)
    normalized = symbol.to_s.strip.upcase
    return nil if normalized.blank? || BitvavoAccount::FIAT_CURRENCIES.include?(normalized)

    Onchain::SecurityResolver.resolve(symbol: normalized)
  end
end
