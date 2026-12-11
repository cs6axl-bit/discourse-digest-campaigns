# frozen_string_literal: true

require "securerandom"

# Admin JSON API for external sends (1.14.0), see lib/digest_campaigns/external.rb. Staff / admin API key only.
module Admin
  class DigestCampaignsExtController < Admin::AdminController
    requires_plugin ::DigestCampaigns::PLUGIN_NAME

    MAX_CONTACTS_PER_CALL = 20_000

    rescue_from ArgumentError, ActiveRecord::RecordInvalid do |e|
      render json: { error: e.message }, status: 422
    end

    def ext
      ::DigestCampaigns::External
    end

    # GET /admin/digest-campaigns/ext/lists.json
    def lists
      render json: { lists: ext.lists }
    end

    # POST /admin/digest-campaigns/ext/contacts.json  { list_key, source, contacts: [{ email, name, meta }] }
    def import_contacts
      raw = body_params
      rows = Array(raw["contacts"])
      raise ArgumentError, "contacts is empty" if rows.empty?
      raise ArgumentError, "max #{MAX_CONTACTS_PER_CALL} contacts per call" if rows.size > MAX_CONTACTS_PER_CALL
      render json: ext.import_contacts(raw["list_key"], rows, source: raw["source"])
    end

    # DELETE /admin/digest-campaigns/ext/contacts.json  { list_key }  (removes the whole list; unsubscribes are kept)
    def delete_list
      lk = ext.normalize_key(body_params["list_key"])
      raise ArgumentError, "list_key is blank" if lk.blank?
      n = DB.exec("DELETE FROM #{ext::CONTACTS} WHERE list_key = :lk", lk: lk)
      render json: { list_key: lk, deleted: n }
    end

    # GET /admin/digest-campaigns/ext/campaigns.json
    def campaigns
      created = ::DigestCampaigns::ExtCampaign.order(created_at: :desc).limit(200).map { |c| c.attributes.except("html_body") }
      render json: { campaigns: created, stats: ext.stats }
    end

    # GET /admin/digest-campaigns/ext/campaigns/:key.json
    def show_campaign
      c = find_campaign!
      render json: { campaign: c.attributes, stats: ext.stats(campaign_key: c.campaign_key).first, count_now: ext.count(c) }
    end

    # POST /admin/digest-campaigns/ext/campaigns.json
    #   { campaign_key, brand, brand_name, list_keys: [] | selection_sql, html_body, subject_lines: [], from_name, send_at,
    #     smtp_only_provider_ids, smtp_avoid_provider_ids, dry_run }
    # dry_run → counts only. Otherwise creates the campaign (enabled) and fills its queue once.
    def create_campaign
      raw = body_params
      key = raw["campaign_key"].to_s.strip
      raise ArgumentError, "campaign_key is blank" if key.blank?
      raise ArgumentError, "campaign_key #{key} exists" if !truthy(raw["dry_run"]) && ::DigestCampaigns::ExtCampaign.exists?(campaign_key: key)
      html = raw["html_body"].to_s
      raise ArgumentError, "html_body is blank" if html.strip.empty?
      raise ArgumentError, "html_body is too large (max 500KB)" if html.bytesize > 500_000
      raise ArgumentError, "html_body has no {{unsubscribe_url}} link" unless html.include?("{{unsubscribe_url}}")
      subjects = Array(raw["subject_lines"]).map { |s| s.to_s.strip }.reject(&:blank?).first(5)
      raise ArgumentError, "subject_lines is empty" if subjects.empty?
      providers = ::DigestCampaigns.smtp_provider_constraints_from(raw["smtp_only_provider_ids"], raw["smtp_avoid_provider_ids"])

      c = ::DigestCampaigns::ExtCampaign.new(
        campaign_key: key,
        brand: ext.normalize_key(raw["brand"]).presence || (raise ArgumentError, "brand is blank"),
        brand_name: raw["brand_name"].to_s.strip.presence,
        list_keys: Array(raw["list_keys"]).map { |k| ext.normalize_key(k) }.reject(&:blank?),
        selection_sql: raw["selection_sql"].to_s.strip.presence,
        html_body: html,
        subject_lines: subjects,
        from_name: raw["from_name"].to_s.strip.presence,
        smtp_only_provider_ids: providers[:smtp_only_provider_ids],
        smtp_avoid_provider_ids: providers[:smtp_avoid_provider_ids],
        links: ext.extract_links(html),
        send_at: raw["send_at"].present? ? Time.zone.parse(raw["send_at"].to_s) : Time.zone.now,
        enabled: true
      )
      raise ArgumentError, "list_keys or selection_sql is required" if c.list_keys.empty? && c.selection_sql.blank?
      ext.audience_sql(c) # validates selection_sql
      counts = ext.count(c)

      if truthy(raw["dry_run"])
        return render json: { dry_run: true, counts: counts, links: c.links, brand: c.brand, send_at: c.send_at }
      end

      c.save!
      added = ext.populate!(c)
      render json: { created: true, id: c.id, campaign_key: c.campaign_key, queued: added, counts: counts, links: c.links.size, send_at: c.send_at }
    end

    # PUT /admin/digest-campaigns/ext/campaigns/:key/enable.json | disable.json
    def enable
      c = find_campaign!
      c.update!(enabled: true)
      render json: { campaign_key: c.campaign_key, enabled: true }
    end

    def disable
      c = find_campaign!
      c.update!(enabled: false)
      render json: { campaign_key: c.campaign_key, enabled: false }
    end

    # POST /admin/digest-campaigns/ext/send-test.json  { test_email, html_body, subject_lines, from_name, brand, brand_name }
    # Sends one real email now (stored as a disabled campaign exttest_<hex> so its unsubscribe / click / open links work).
    def test_send
      raw = body_params
      to = ext.normalize_email(raw["test_email"]) or raise ArgumentError, "test_email is not a valid address"
      html = raw["html_body"].to_s
      raise ArgumentError, "html_body is blank" if html.strip.empty?
      subjects = Array(raw["subject_lines"]).map { |s| s.to_s.strip }.reject(&:blank?)
      subjects = ["Test"] if subjects.empty?
      providers = ::DigestCampaigns.smtp_provider_constraints_from(raw["smtp_only_provider_ids"], raw["smtp_avoid_provider_ids"])
      c = ::DigestCampaigns::ExtCampaign.create!(
        campaign_key: "exttest_#{Time.zone.now.strftime('%y%m%d%H%M')}_#{SecureRandom.hex(3)}",
        brand: ext.normalize_key(raw["brand"]).presence || "test",
        brand_name: raw["brand_name"].to_s.strip.presence,
        list_keys: [], html_body: html, subject_lines: subjects, from_name: raw["from_name"].to_s.strip.presence,
        smtp_only_provider_ids: providers[:smtp_only_provider_ids], smtp_avoid_provider_ids: providers[:smtp_avoid_provider_ids],
        links: ext.extract_links(html), send_at: Time.zone.now, enabled: false
      )
      results = subjects.map do |subject|
        # one queue row per test address (unique campaign_key + email); every subject is sent through it
        qid = DB.query_single(<<~SQL, k: c.campaign_key, e: to, s: subject[0, 1000]).first
          INSERT INTO #{ext::QUEUE} (campaign_key, email, status, attempts, subject, created_at, updated_at)
          VALUES (:k, :e, 'processing', 1, :s, NOW(), NOW())
          ON CONFLICT (campaign_key, email) DO UPDATE SET subject = EXCLUDED.subject, updated_at = NOW()
          RETURNING id
        SQL
        msg, = ext.deliver!(c, qid, to, subject: subject)
        blocked = ::DigestCampaigns.smtp_constraints_block_reason(msg)
        DB.exec("UPDATE #{ext::QUEUE} SET status = :s, sent_at = NOW(), last_error = :err WHERE id = :id",
                id: qid, s: blocked ? "failed" : "sent", err: blocked)
        { subject: subject, queue_id: qid, sent: blocked.nil?, blocked: blocked, from: Array(msg.from).first, message_id: msg.message_id }
      end
      render json: { campaign_key: c.campaign_key, to: to, results: results }
    end

    # GET /admin/digest-campaigns/ext/unsubscribes.json?brand=&since=&limit=
    def unsubscribes
      lim = params[:limit].to_i.clamp(1, 100_000)
      lim = 10_000 if params[:limit].blank?
      where = ["true"]
      args = { lim: lim }
      if params[:brand].present?
        where << "brand = :b"
        args[:b] = params[:brand].to_s
      end
      if params[:since].present?
        where << "created_at >= :since"
        args[:since] = Time.zone.parse(params[:since].to_s)
      end
      rows = DB.query(<<~SQL, args).map(&:to_h)
        SELECT brand, email, campaign_key, reason, created_at FROM #{ext::UNSUBS} WHERE #{where.join(' AND ')} ORDER BY created_at DESC LIMIT :lim
      SQL
      by_brand = DB.query("SELECT brand, reason, count(*)::int n FROM #{ext::UNSUBS} GROUP BY 1, 2 ORDER BY 1, 2").map(&:to_h)
      render json: { unsubscribes: rows, totals: by_brand }
    end

    # POST /admin/digest-campaigns/ext/unsubscribes.json  { brand ('*' = all brands), emails: [], reason: manual|import }
    def add_unsubscribes
      raw = body_params
      brand = raw["brand"].to_s.strip == "*" ? "*" : ext.normalize_key(raw["brand"])
      raise ArgumentError, "brand is blank" if brand.blank?
      reason = %w[manual import].include?(raw["reason"].to_s) ? raw["reason"].to_s : "manual"
      ok = 0
      bad = 0
      Array(raw["emails"]).first(100_000).each do |e|
        ext.normalize_email(e) ? (ext.unsubscribe!(email: e, brand: brand, reason: reason) && ok += 1) : bad += 1
      end
      render json: { brand: brand, added: ok, invalid: bad }
    end

    # DELETE /admin/digest-campaigns/ext/unsubscribes.json  { brand, email }  (re-subscribe; only on the person's own request)
    def remove_unsubscribe
      raw = body_params
      em = ext.normalize_email(raw["email"]) or raise ArgumentError, "bad email"
      n = DB.exec("DELETE FROM #{ext::UNSUBS} WHERE email = :e AND brand = :b", e: em, b: raw["brand"].to_s.strip)
      render json: { email: em, brand: raw["brand"], removed: n }
    end

    private

    def body_params
      params.to_unsafe_h.except("controller", "action", "format", "digest_campaigns_ext")
    end

    def truthy(v)
      %w[1 true yes on].include?(v.to_s.downcase)
    end

    def find_campaign!
      ::DigestCampaigns::ExtCampaign.find_by(campaign_key: params[:key].to_s) || raise(Discourse::NotFound)
    end
  end
end
