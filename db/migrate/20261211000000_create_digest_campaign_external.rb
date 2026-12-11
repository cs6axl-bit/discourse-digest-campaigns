# frozen_string_literal: true

# External sends (1.14.0, owner 2026-12-11): campaigns to email addresses that are NOT forum users, with their own
# contact lists, own per-brand unsubscribe list, own queue (= send log) and own open / click events. Nothing here
# touches users / user_emails / user_options or the forum's digest_campaign_queue.
class CreateDigestCampaignExternal < ActiveRecord::Migration[7.0]
  def up
    unless table_exists?(:digest_campaign_ext_contacts)
      create_table :digest_campaign_ext_contacts do |t|
        t.string :list_key, limit: 100, null: false
        t.string :email, limit: 320, null: false # lower-cased + trimmed
        t.string :name, limit: 200
        t.string :source, limit: 200
        t.jsonb :meta, null: false, default: {}
        t.timestamps null: false
      end
      add_index :digest_campaign_ext_contacts, %i[list_key email], unique: true, name: "dc_ext_contacts_list_email_uq"
      add_index :digest_campaign_ext_contacts, :email, name: "dc_ext_contacts_email_idx"
    end

    unless table_exists?(:digest_campaign_ext_unsubscribes)
      # brand '*' = unsubscribed from every brand
      create_table :digest_campaign_ext_unsubscribes do |t|
        t.string :brand, limit: 100, null: false
        t.string :email, limit: 320, null: false
        t.string :campaign_key, limit: 200
        t.bigint :queue_id
        t.string :reason, limit: 32, null: false, default: "link" # link | manual | import
        t.string :ip, limit: 64
        t.text :user_agent
        t.datetime :created_at, null: false
      end
      add_index :digest_campaign_ext_unsubscribes, %i[brand email], unique: true, name: "dc_ext_unsub_brand_email_uq"
      add_index :digest_campaign_ext_unsubscribes, :email, name: "dc_ext_unsub_email_idx"
      add_index :digest_campaign_ext_unsubscribes, :campaign_key, name: "dc_ext_unsub_campaign_idx"
    end

    unless table_exists?(:digest_campaign_ext_campaigns)
      create_table :digest_campaign_ext_campaigns do |t|
        t.string :campaign_key, limit: 200, null: false
        t.string :brand, limit: 100, null: false
        t.string :brand_name, limit: 200 # shown on the unsubscribe page
        t.jsonb :list_keys, null: false, default: []
        t.text :selection_sql # optional: SELECT ... AS email (used instead of list_keys)
        t.text :html_body, null: false
        t.jsonb :subject_lines, null: false, default: []
        t.string :from_name, limit: 200
        t.jsonb :smtp_only_provider_ids, null: false, default: []
        t.jsonb :smtp_avoid_provider_ids, null: false, default: []
        t.jsonb :links, null: false, default: [] # tracked destination URLs, index = link number in /dcx/c/
        t.boolean :enabled, null: false, default: true
        t.datetime :send_at
        t.integer :populated_count, null: false, default: 0
        t.timestamps null: false
      end
      add_index :digest_campaign_ext_campaigns, :campaign_key, unique: true, name: "dc_ext_campaigns_key_uq"
    end

    unless table_exists?(:digest_campaign_ext_queue)
      create_table :digest_campaign_ext_queue do |t|
        t.string :campaign_key, limit: 200, null: false
        t.string :email, limit: 320, null: false
        t.string :status, limit: 32, null: false, default: "queued" # queued | processing | sent | failed | skipped_*
        t.datetime :not_before
        t.integer :attempts, null: false, default: 0
        t.datetime :locked_at
        t.datetime :sent_at
        t.string :subject, limit: 1000
        t.datetime :opened_at
        t.integer :opens, null: false, default: 0
        t.datetime :clicked_at
        t.integer :clicks, null: false, default: 0
        t.datetime :unsubscribed_at
        t.text :last_error
        t.timestamps null: false
      end
      add_index :digest_campaign_ext_queue, %i[campaign_key email], unique: true, name: "dc_ext_queue_campaign_email_uq"
      add_index :digest_campaign_ext_queue, %i[status not_before id], name: "dc_ext_queue_claim_idx"
      add_index :digest_campaign_ext_queue, :email, name: "dc_ext_queue_email_idx"
    end

    unless table_exists?(:digest_campaign_ext_events)
      create_table :digest_campaign_ext_events do |t|
        t.bigint :queue_id, null: false
        t.string :kind, limit: 16, null: false # open | click | unsub_view | unsub
        t.integer :link_no
        t.string :ip, limit: 64
        t.text :user_agent
        t.datetime :created_at, null: false
      end
      add_index :digest_campaign_ext_events, %i[queue_id kind], name: "dc_ext_events_queue_kind_idx"
      add_index :digest_campaign_ext_events, :created_at, name: "dc_ext_events_created_idx"
    end
  end

  def down
    %i[digest_campaign_ext_events digest_campaign_ext_queue digest_campaign_ext_campaigns
       digest_campaign_ext_unsubscribes digest_campaign_ext_contacts].each do |t|
      drop_table t if table_exists?(t)
    end
  end
end
