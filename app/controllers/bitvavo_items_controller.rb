# frozen_string_literal: true

class BitvavoItemsController < ApplicationController
  include SafeReturnPath

  before_action :require_admin!
  before_action :set_bitvavo_item, only: %i[update destroy sync setup_accounts complete_account_setup]
  before_action :set_writable_account, only: %i[select_existing_account link_existing_account]
  rescue_from ActiveRecord::RecordNotUnique, with: :handle_duplicate_key

  # Creates a new Bitvavo connection from the settings panel form, sets its
  # institution branding, and queues the first sync.
  def create
    @bitvavo_item = Current.family.bitvavo_items.build(bitvavo_item_params)
    @bitvavo_item.name ||= t(".default_name")

    if @bitvavo_item.save
      @bitvavo_item.set_bitvavo_institution_defaults!
      @bitvavo_item.sync_later
      redirect_to settings_providers_path, notice: t(".success"), status: :see_other
    else
      render_bitvavo_panel(alert: @bitvavo_item.errors.full_messages.join(", "))
    end
  end

  # Updates a connection's editable fields (name, sync start date, and
  # optionally new credentials).
  def update
    if @bitvavo_item.update(bitvavo_item_params)
      render_bitvavo_panel(notice: t(".success"))
    else
      render_bitvavo_panel(alert: @bitvavo_item.errors.full_messages.join(", "))
    end
  end

  # Unlinks every account from this connection, then schedules the
  # connection itself for asynchronous deletion.
  def destroy
    outcome = @bitvavo_item.disconnect
    if outcome == :scheduled
      redirect_to settings_providers_path, notice: t(".success")
    else
      redirect_to settings_providers_path, alert: t(".#{outcome}")
    end
  end

  # Queues a manual sync, unless one is already running.
  def sync
    @bitvavo_item.sync_later unless @bitvavo_item.syncing?
    return render_bitvavo_panel(notice: t("settings.providers.sync_provider_in_progress")) if provider_panel_form?

    respond_to do |format|
      format.html { redirect_back_or_to settings_providers_path }
      format.json { head :ok }
    end
  end

  # Entry point for adding a new Bitvavo-backed account: resolves which
  # connection to use (from the param, or the family's only credentialed
  # one) and redirects into account setup, or back with a selection prompt
  # when the connection is ambiguous or missing.
  def select_accounts
    account_flow = bitvavo_item_account_flow_context
    bitvavo_item = account_flow[:bitvavo_item]

    unless bitvavo_item
      message = bitvavo_item_selection_message(account_flow[:credentialed_items])
      frame_redirect_to(settings_providers_path, alert: message)
      return
    end

    redirect_to setup_accounts_bitvavo_item_path(bitvavo_item, return_to: safe_return_to_path), status: :see_other
  end

  # Resolve the selected connection before opening its account setup dialog.
  def link_accounts
    bitvavo_item = bitvavo_item_account_flow_context[:bitvavo_item]
    unless bitvavo_item
      redirect_to settings_providers_path, alert: t(".select_connection")
      return
    end

    redirect_to setup_accounts_bitvavo_item_path(bitvavo_item), status: :see_other
  end

  # Renders the dialog for picking which unlinked Bitvavo account to attach
  # to an existing manual Crypto exchange account.
  def select_existing_account
    account_flow = bitvavo_item_account_flow_context
    @bitvavo_item = account_flow[:bitvavo_item]

    unless @account.manual_crypto_exchange?
      redirect_to accounts_path, alert: t("bitvavo_items.link_existing_account.errors.only_manual")
      return
    end

    unless @bitvavo_item
      redirect_to settings_providers_path, alert: bitvavo_item_selection_message(account_flow[:credentialed_items])
      return
    end

    @available_bitvavo_accounts = @bitvavo_item.bitvavo_accounts.unlinked.for_display.order(:name)

    render :select_existing_account, layout: false
  end

  # Links a chosen unlinked Bitvavo account to an existing manual account
  # and queues a sync so its data imports immediately.
  def link_existing_account
    bitvavo_item = bitvavo_item_account_flow_context[:bitvavo_item]

    unless @account.manual_crypto_exchange?
      return redirect_or_flash_error(t(".errors.only_manual"), account_path(@account))
    end

    unless bitvavo_item
      redirect_to settings_providers_path, alert: t(".select_connection")
      return
    end

    bitvavo_account = bitvavo_item.bitvavo_accounts.find_by(id: params[:bitvavo_account_id])
    unless bitvavo_account
      return redirect_or_flash_error(t(".errors.invalid_bitvavo_account"), account_path(@account))
    end

    case bitvavo_account.link_existing_account(@account)
    when :unavailable
      return redirect_or_flash_error(t(".errors.bitvavo_account_already_linked"), account_path(@account))
    when :failed
      return redirect_or_flash_error(t(".errors.link_failed"), account_path(@account))
    end

    bitvavo_item.sync_later

    redirect_to accounts_path, notice: t(".success")
  end

  # Renders the dialog listing this connection's not-yet-imported accounts
  # for the user to select from.
  def setup_accounts
    @bitvavo_accounts = @bitvavo_item.bitvavo_accounts.unlinked.for_display.order(:name)
  end

  def complete_account_setup
    selected = Array(params[:selected_accounts]).compact_blank
    provider_account = @bitvavo_item.bitvavo_accounts.find_by(id: selected)
    outcome = provider_account&.import_into_new_account

    @bitvavo_item.update!(pending_account_setup: @bitvavo_item.bitvavo_accounts.unlinked.exists?)
    @bitvavo_item.sync_later if outcome.in?([ :imported, :processing_failed ])

    case outcome
    when :imported
      flash[:notice] = t(".success", count: 1)
    when :processing_failed
      flash[:alert] = t(".processing_failed")
    when :failed
      flash[:alert] = t(".setup_failed", count: 1)
    else
      flash[:notice] = selected.empty? ? t(".none_selected") : t(".no_accounts")
    end

    redirect_to safe_return_to_path || accounts_path, status: :see_other
  end

  private
    def render_bitvavo_panel(**messages)
      @bitvavo_items = Current.family.bitvavo_items.for_panel if turbo_panel_request?
      render_provider_panel("bitvavo", **messages)
    end

    def set_writable_account
      @account = Current.family.accounts.find(params[:account_id])
      require_account_permission!(@account, :write, redirect_path: accounts_path)
    end

    def handle_duplicate_key(error)
      constraint = error.cause.result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) if error.cause.is_a?(PG::UniqueViolation)
      raise error unless constraint == "index_bitvavo_items_on_active_family_key"

      @bitvavo_item.errors.add(:api_key, :taken)
      render_bitvavo_panel(alert: @bitvavo_item.errors.full_messages.join(", "))
    end

    # Loads the connection scoped to the current family, 404ing if it
    # doesn't belong to them.
    def set_bitvavo_item
      @bitvavo_item = Current.family.bitvavo_items.active.find(params[:id])
    end

    # Permitted connection attributes. Blank credential fields are dropped
    # on update so re-submitting the edit form without touching them doesn't
    # overwrite already-stored credentials with blanks.
    def bitvavo_item_params
      permitted = params.require(:bitvavo_item).permit(:name, :sync_start_date, :api_key, :api_secret)
      if @bitvavo_item&.persisted?
        permitted.delete(:api_key) if permitted[:api_key].blank?
        permitted.delete(:api_secret) if permitted[:api_secret].blank?
      end
      permitted
    end

    # Resolves which connection an account-linking flow should act on: the
    # one named by params[:bitvavo_item_id], or the family's only
    # credentialed connection when there's exactly one and no id was given.
    # Also returns every credentialed connection, for the selection prompt
    # when the target is ambiguous.
    def bitvavo_item_account_flow_context
      items = Current.family.credentialed_bitvavo_items
      item = Current.family.resolve_bitvavo_item(params[:bitvavo_item_id], items: items)
      { bitvavo_item: item, credentialed_items: items }
    end

    # Explains why no connection could be resolved: ambiguous (multiple
    # connections, none specified) versus none configured at all.
    def bitvavo_item_selection_message(credentialed_items)
      if credentialed_items.count > 1 && params[:bitvavo_item_id].blank?
        t("bitvavo_items.select_accounts.select_connection")
      else
        t("bitvavo_items.select_accounts.no_credentials_configured")
      end
    end

    # Reports an error from a linking action: a flash Turbo Stream for a
    # frame request, or a redirect with an alert otherwise.
    def redirect_or_flash_error(message, fallback_path)
      if turbo_frame_request?
        flash.now[:alert] = message
        render turbo_stream: Array(flash_notification_stream_items)
      else
        redirect_to fallback_path, alert: message
      end
    end
end
