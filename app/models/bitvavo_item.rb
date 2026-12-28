# frozen_string_literal: true

# One Bitvavo connection: a read-only API key owned by a family, with one
# combined BitvavoAccount under it.
class BitvavoItem < ApplicationRecord
  include Syncable, Provided, Unlinking, Encryptable, DestroyableLater

  BRAND_COLOR = "#0051FF"

  enum :status, { good: "good", requires_update: "requires_update" }, default: :good

  if encryption_ready?
    encrypts :api_key, deterministic: true
    encrypts :api_secret
    encrypts :raw_payload
  end

  validates :name, :api_key, :api_secret, presence: true
  validates :api_key, uniqueness: { scope: :family_id, conditions: -> { active } }, unless: :scheduled_for_deletion?

  belongs_to :family
  has_one_attached :logo, dependent: :purge_later

  has_many :bitvavo_accounts, dependent: :destroy
  has_many :accounts, through: :bitvavo_accounts

  scope :active, -> { where(scheduled_for_deletion: false) }
  scope :syncable, -> { active }
  scope :ordered, -> { order(created_at: :desc) }
  scope :needs_update, -> { where(status: :requires_update) }
  scope :credentials_configured, -> { where.not(api_key: [ nil, "" ]).where.not(api_secret: nil) }

  before_validation :strip_credentials

  # Preload the small account summaries first so the through association
  # can reuse them without fetching every connection's encrypted history.
  def self.for_cards
    items = ordered.load
    ActiveRecord::Associations::Preloader.new(
      records: items, associations: :bitvavo_accounts, scope: BitvavoAccount.for_display
    ).call
    ActiveRecord::Associations::Preloader.new(records: items, associations: [ :accounts, { bitvavo_accounts: :account } ]).call
    items
  end

  def self.for_panel
    items = active.for_cards
    Current.latest_sync_by_syncable = Current.latest_sync_by_syncable.to_h.merge(Sync.latest_by_syncable(items))
    Current.syncing_by_syncable = Current.syncing_by_syncable.to_h.merge(Sync.syncing_by_syncable(items))
    items
  end

  def import_latest_bitvavo_data
    provider = bitvavo_provider
    raise StandardError, "Bitvavo credentials not configured" unless provider

    BitvavoItem::Importer.new(self, bitvavo_provider: provider).import
  end

  # One result per linked, visible account. A failure is captured and reported
  # rather than raised, so the syncer can fail the sync once for all of them.
  def process_accounts
    bitvavo_accounts.joins(:account).merge(Account.visible).map do |bitvavo_account|
      result = BitvavoAccount::Processor.new(bitvavo_account).process
      { bitvavo_account_id: bitvavo_account.id, success: result&.dig(:success) == true, result: result }
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: "error",
        message: "Failed to process Bitvavo account",
        source: self.class.name,
        provider_key: "bitvavo",
        family: family,
        account_provider: bitvavo_account.account_provider,
        metadata: { bitvavo_item_id: id, bitvavo_account_id: bitvavo_account.id, error_class: e.class.name }
      )
      { bitvavo_account_id: bitvavo_account.id, success: false, error_class: e.class.name }
    end
  end

  def schedule_account_syncs(parent_sync: nil, window_start_date: nil, window_end_date: nil)
    return [] if accounts.empty?

    accounts.visible.map do |account|
      account.sync_later(
        parent_sync: parent_sync,
        window_start_date: window_start_date,
        window_end_date: window_end_date
      )
      { account_id: account.id, success: true }
    rescue StandardError => e
      { account_id: account.id, success: false, error_class: e.class.name }
    end
  end

  def upsert_bitvavo_snapshot!(payload)
    update!(raw_payload: payload)
  end

  def has_completed_initial_setup?
    accounts.any?
  end

  def connection_error
    latest = latest_sync_record
    return latest.error if latest&.failed? && latest.error.present?

    I18n.t("bitvavo_items.bitvavo_item.reconnect") if requires_update?
  end

  def sync_status_summary
    total = total_accounts_count
    linked = linked_accounts_count
    unlinked = total - linked

    if total.zero?
      I18n.t("bitvavo_items.bitvavo_item.sync_status.no_accounts")
    elsif unlinked.zero?
      I18n.t("bitvavo_items.bitvavo_item.sync_status.all_synced", count: linked)
    else
      I18n.t("bitvavo_items.bitvavo_item.sync_status.partial_sync", linked_count: linked, unlinked_count: unlinked)
    end
  end

  def linked_accounts_count
    accounts.size
  end

  def unlinked_accounts_count
    total_accounts_count - linked_accounts_count
  end

  def total_accounts_count
    bitvavo_accounts.size
  end

  # The active combined accounts among `account_ids` whose last sync left a
  # warning (stale rate or prices, missing prices, carried-forward staking).
  def accounts_with_warnings(account_ids)
    bitvavo_accounts.select do |provider_account|
      linked = provider_account.account
      linked&.active? && account_ids.include?(linked.id) && provider_account.warning_messages.any?
    end
  end

  def institution_display_name
    institution_name.presence || institution_domain.presence || name
  end

  def credentials_configured?
    api_key.to_s.strip.present? && api_secret.to_s.strip.present?
  end

  def set_bitvavo_institution_defaults!
    update!(
      institution_name: "Bitvavo",
      institution_domain: "bitvavo.com",
      institution_url: "https://bitvavo.com",
      institution_color: BRAND_COLOR
    )
  end

  private

    def strip_credentials
      self.api_key = api_key.to_s.strip if api_key_changed? && !api_key.nil?
      self.api_secret = api_secret.to_s.strip if api_secret_changed? && !api_secret.nil?
    end
end
