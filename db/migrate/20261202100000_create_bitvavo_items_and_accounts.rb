class CreateBitvavoItemsAndAccounts < ActiveRecord::Migration[8.1]
  def change
    create_table :bitvavo_items, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: true
      t.string :name
      t.text :api_key
      t.text :api_secret
      t.string :status, null: false, default: "good"
      t.boolean :scheduled_for_deletion, null: false, default: false
      t.boolean :pending_account_setup, null: false, default: false
      t.datetime :sync_start_date
      t.jsonb :raw_payload
      t.string :institution_name
      t.string :institution_domain
      t.string :institution_url
      t.string :institution_color
      t.timestamps
    end
    add_index :bitvavo_items, :status
    add_index :bitvavo_items, [ :family_id, :api_key ], unique: true,
              where: "scheduled_for_deletion = false", name: "index_bitvavo_items_on_active_family_key"

    create_table :bitvavo_accounts, id: :uuid do |t|
      # Indexed through the unique (bitvavo_item_id, account_id) index below.
      t.references :bitvavo_item, type: :uuid, null: false, foreign_key: true, index: false
      t.string :account_id, null: false
      t.string :account_type
      t.string :name
      t.string :currency
      t.decimal :current_balance, precision: 19, scale: 4
      t.jsonb :extra, null: false, default: {}
      t.jsonb :institution_metadata
      t.jsonb :raw_payload
      t.jsonb :raw_transactions_payload
      t.timestamps
    end
    add_index :bitvavo_accounts, :account_type
    add_index :bitvavo_accounts, [ :bitvavo_item_id, :account_id ], unique: true,
              name: "index_bitvavo_accounts_on_item_and_account_id"
  end
end
