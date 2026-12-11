# frozen_string_literal: true

# EXTERNAL SENDS (1.14.0, owner 2026-12-11 "i need to be able to send to emails that are not forum users, and keep track of
# unsubscribes"): campaigns to plain email addresses (contact lists), sent exactly as written (raw HTML), through the same
# Email::Sender + discourse-multi-smtp-router path and the same per-minute budget as forum campaigns.
#
#   contacts      digest_campaign_ext_contacts      (list_key, email): imported lists, NOT forum users
#   unsubscribes  digest_campaign_ext_unsubscribes  per BRAND ('*' = every brand); separate from the forum's own unsubscribes
#   campaigns     digest_campaign_ext_campaigns     brand, list_keys or selection_sql, html, subjects, from name
#   queue         digest_campaign_ext_queue         one row per recipient = the send log (sent / opens / clicks / unsub)
#   events        digest_campaign_ext_events        every open / click / unsubscribe hit with ip + user agent
#
# Never sent to: anyone on the brand's (or '*') unsubscribe list, anyone on our suppression list mail_suppression (active:
# complaints, ESP unsubscribes, hard bounces, dead domains …, rebuilt hourly from esp_webhook_events), a forum user with
# digests switched off (owner rule: never mail digests-off users), a typo domain (s250626_typos_table).
# Checked when the queue is filled AND again right before each send.
#
# Per recipient the HTML gets: {{unsubscribe_url}} → /dcx/u/<token> (a confirm page: link scanners open links, a button
# POST records the unsubscribe), {{name}} → the contact's name, tracked links → /dcx/c/<token> (302 to the original URL),
# an open pixel /dcx/o/<token>.gif. No List-Unsubscribe headers (owner: no inbox-button handling).
module ::DigestCampaigns
  module External
    CONTACTS = "digest_campaign_ext_contacts"
    UNSUBS = "digest_campaign_ext_unsubscribes"
    CAMPAIGNS = "digest_campaign_ext_campaigns"
    QUEUE = "digest_campaign_ext_queue"
    EVENTS = "digest_campaign_ext_events"
    EMAIL_TYPE = "dc_external"
    EMAIL_RX = /\A[^@\s<>"',;]+@[a-z0-9.-]+\.[a-z]{2,}\z/i

    def self.enabled?
      SiteSetting.digest_campaigns_enabled && SiteSetting.digest_campaigns_ext_enabled
    end

    def self.normalize_email(e)
      s = e.to_s.strip.downcase
      s.match?(EMAIL_RX) ? s : nil
    end

    def self.normalize_key(k)
      k.to_s.strip.downcase.gsub(/[^a-z0-9_.-]+/, "_")[0, 100]
    end

    # ---- tokens (HMAC, so nobody can unsubscribe / track someone else) ----
    def self.secret
      @secret ||= "#{GlobalSetting.safe_secret_key_base}:dc-external"
    end

    def self.sign(str)
      OpenSSL::HMAC.hexdigest("SHA256", secret, str.to_s)[0, 20]
    end

    def self.valid?(str, sig)
      sig.is_a?(String) && sig.length == 20 && ActiveSupport::SecurityUtils.secure_compare(sign(str), sig)
    end

    def self.unsubscribe_url(qid) = "#{Discourse.base_url}/dcx/u/#{qid}-#{sign("u#{qid}")}"
    def self.open_url(qid) = "#{Discourse.base_url}/dcx/o/#{qid}-#{sign("o#{qid}")}.gif"
    def self.click_url(qid, n) = "#{Discourse.base_url}/dcx/c/#{qid}-#{n}-#{sign("c#{qid}-#{n}")}"

    # ---- suppression (SQL on an email expression) ----
    def self.typo_table?
      DB.query_single("SELECT to_regclass('public.s250626_typos_table') IS NOT NULL").first == true
    end

    def self.suppression_table?
      DB.query_single("SELECT to_regclass('public.mail_suppression') IS NOT NULL").first == true
    end

    # Conditions that keep an address out; `e` = SQL expression of the lower-cased email, brand bound as :brand
    def self.not_suppressed_sql(e)
      parts = []
      parts << "NOT EXISTS (SELECT 1 FROM #{UNSUBS} _u WHERE _u.email = #{e} AND _u.brand IN (:brand, '*'))"
      parts << "NOT EXISTS (SELECT 1 FROM mail_suppression _s WHERE _s.email = #{e} AND _s.active)" if suppression_table?
      parts << "NOT EXISTS (SELECT 1 FROM user_emails _ue JOIN user_options _uo ON _uo.user_id = _ue.user_id " \
               "WHERE lower(_ue.email) = #{e} AND _uo.email_digests = false)"
      parts << "NOT EXISTS (SELECT 1 FROM s250626_typos_table _t WHERE lower(_t.domain) = split_part(#{e}, '@', 2))" if typo_table?
      parts.join(" AND ")
    end

    # Why an address is out right now (nil = sendable)
    def self.suppressed_reason(email, brand)
      return "unsubscribed" if DB.query_single("SELECT 1 FROM #{UNSUBS} WHERE email = :e AND brand IN (:b, '*') LIMIT 1", e: email, b: brand).present?
      if suppression_table? && (r = DB.query_single("SELECT reason FROM mail_suppression WHERE email = :e AND active LIMIT 1", e: email).first)
        return "suppressed_#{r}"
      end
      if DB.query_single(<<~SQL, e: email).present?
          SELECT 1 FROM user_emails ue JOIN user_options uo ON uo.user_id = ue.user_id
          WHERE lower(ue.email) = :e AND uo.email_digests = false LIMIT 1
        SQL
        return "forum_digests_off"
      end
      if typo_table? && DB.query_single("SELECT 1 FROM s250626_typos_table WHERE lower(domain) = split_part(:e, '@', 2) LIMIT 1", e: email).present?
        return "typo_domain"
      end
      nil
    end

    # ---- contacts ----
    # rows: [{ email:, name:, meta: {} }]; returns { added:, updated:, invalid: }
    def self.import_contacts(list_key, rows, source: nil)
      lk = normalize_key(list_key)
      raise ArgumentError, "list_key is blank" if lk.blank?
      good = {}
      invalid = 0
      Array(rows).each do |r|
        r = r.to_h.transform_keys(&:to_s)
        em = normalize_email(r["email"])
        if em.nil?
          invalid += 1
          next
        end
        good[em] = { name: r["name"].to_s.strip[0, 200].presence, meta: (r["meta"].is_a?(Hash) ? r["meta"] : {}) }
      end
      added = 0
      updated = 0
      good.each_slice(1000) do |slice|
        values = slice.map { |em, v| [em, v[:name], v[:meta].to_json] }
        res = DB.query(<<~SQL, lk: lk, src: source.to_s[0, 200].presence, emails: values.map { _1[0] }, names: values.map { _1[1] }, metas: values.map { _1[2] })
          INSERT INTO #{CONTACTS} (list_key, email, name, source, meta, created_at, updated_at)
          SELECT :lk, x.email, x.name, :src, x.meta::jsonb, NOW(), NOW()
          FROM unnest(ARRAY[:emails]::text[], ARRAY[:names]::text[], ARRAY[:metas]::text[]) AS x(email, name, meta)
          ON CONFLICT (list_key, email) DO UPDATE
            SET name = COALESCE(EXCLUDED.name, #{CONTACTS}.name), meta = #{CONTACTS}.meta || EXCLUDED.meta, updated_at = NOW()
          RETURNING (xmax = 0) AS inserted
        SQL
        res.each { |row| row.inserted ? added += 1 : updated += 1 }
      end
      { list_key: lk, added: added, updated: updated, invalid: invalid }
    end

    def self.lists
      DB.query(<<~SQL).map { |r| r.to_h }
        SELECT c.list_key, count(*)::int AS contacts,
               count(*) FILTER (WHERE EXISTS (SELECT 1 FROM user_emails ue WHERE lower(ue.email) = c.email))::int AS forum_users,
               min(c.created_at) AS first_added, max(c.created_at) AS last_added
        FROM #{CONTACTS} c GROUP BY c.list_key ORDER BY c.list_key
      SQL
    end

    # ---- campaign audience ----
    def self.audience_sql(campaign)
      if campaign.selection_sql.to_s.strip.present?
        inner = ::DigestCampaigns.validate_campaign_sql!(campaign.selection_sql)
        "SELECT DISTINCT lower(trim(x.email::text)) AS email, NULL::text AS name FROM (#{inner}) x WHERE x.email IS NOT NULL"
      else
        "SELECT DISTINCT ON (c.email) c.email, c.name FROM #{CONTACTS} c WHERE c.list_key IN (:lists) ORDER BY c.email, c.id"
      end
    end

    def self.audience_params(campaign)
      { lists: (Array(campaign.list_keys).presence || ["-none-"]), brand: campaign.brand }
    end

    # { total:, sendable:, out: } without writing anything
    def self.count(campaign)
      a = audience_sql(campaign)
      row = DB.query(<<~SQL, audience_params(campaign)).first
        SELECT count(*)::int AS total,
               count(*) FILTER (WHERE #{not_suppressed_sql("a.email")})::int AS sendable
        FROM (#{a}) a WHERE a.email ~ '^[^@[:space:]]+@[^@[:space:]]+[.][a-z]{2,}$'
      SQL
      { total: row.total, sendable: row.sendable, out: row.total - row.sendable }
    end

    # Fills the queue once (like forum campaigns). Returns rows added.
    def self.populate!(campaign)
      a = audience_sql(campaign)
      n = DB.exec(<<~SQL, audience_params(campaign).merge(key: campaign.campaign_key, nb: campaign.send_at || Time.zone.now))
        INSERT INTO #{QUEUE} (campaign_key, email, status, not_before, created_at, updated_at)
        SELECT :key, a.email, 'queued', :nb, NOW(), NOW()
        FROM (#{a}) a
        WHERE a.email ~ '^[^@[:space:]]+@[^@[:space:]]+[.][a-z]{2,}$' AND #{not_suppressed_sql("a.email")}
        ORDER BY random()
        ON CONFLICT (campaign_key, email) DO NOTHING
      SQL
      DB.exec("UPDATE #{CAMPAIGNS} SET populated_count = populated_count + :n, updated_at = NOW() WHERE id = :id", n: n.to_i, id: campaign.id)
      n.to_i
    end

    # ---- HTML ----
    def self.http_href?(u)
      u.to_s.match?(%r{\Ahttps?://}i) && !u.to_s.include?("{{")
    end

    def self.extract_links(html)
      # only <a> links: a <link href> stylesheet is fetched on every open and would count as a click
      html.to_s.scan(/<a\b[^>]*?\bhref\s*=\s*(["'])(.*?)\1/im).map { |_, u| CGI.unescapeHTML(u.to_s.strip) }.select { |u| http_href?(u) }.uniq
    end

    def self.personalize(campaign, qid, html, name: nil, track: true)
      links = Array(campaign.links)
      out = html.to_s.gsub("<!--dc:raw-->", "")
      if track && SiteSetting.digest_campaigns_ext_track_clicks && links.any?
        out = out.gsub(/(<a\b[^>]*?\bhref\s*=\s*)(["'])(.*?)\2/im) do
          pre, q, raw = Regexp.last_match(1), Regexp.last_match(2), Regexp.last_match(3)
          n = links.index(CGI.unescapeHTML(raw.to_s.strip))
          n.nil? ? Regexp.last_match(0) : "#{pre}#{q}#{click_url(qid, n)}#{q}"
        end
      end
      out = out.gsub("{{unsubscribe_url}}", ERB::Util.html_escape(unsubscribe_url(qid)))
      out = out.gsub("{{name}}", ERB::Util.html_escape(name.to_s))
      if track && SiteSetting.digest_campaigns_ext_track_opens
        pixel = %(<img src="#{open_url(qid)}" width="1" height="1" alt="" style="display:block;border:0;width:1px;height:1px;overflow:hidden" />)
        out = out.match?(%r{</body>}i) ? out.sub(%r{</body>}i) { "#{pixel}</body>" } : out + pixel
      end
      out
    end

    def self.text_from_html(html)
      doc = Nokogiri::HTML(html.to_s)
      doc.css("head, style, script, title").remove
      doc.css("img").each { |i| i.replace(i["alt"].to_s.strip.present? && i["width"].to_s != "1" ? "[#{i['alt'].strip}]" : "") }
      doc.css("a").each do |a|
        href = a["href"].to_s
        label = a.text.to_s.gsub(/\s+/, " ").strip
        a.replace(href.match?(%r{\Ahttps?://}i) ? (label.present? ? "#{label} ( #{href} )" : href) : label)
      end
      doc.css("br").each { |b| b.replace("\n") }
      doc.css("p, div, tr, h1, h2, h3, h4, li, table").each { |n| n.add_next_sibling("\n") }
      doc.text.to_s.gsub(/[ \t ]+/, " ").gsub(/ *\n */, "\n").gsub(/\n{3,}/, "\n\n").strip
    end

    class Mailer < ActionMailer::Base
      include Email::BuildEmailHelper

      def ext_email(to, subject:, html:, text:, from_alias:)
        build_email(to, subject: subject, html_override: html.dup, body: text, from_alias: from_alias.presence, add_unsubscribe_link: false)
      end
    end

    # Builds + sends one message. Returns the Mail::Message (after Email::Sender).
    def self.deliver!(campaign, qid, email, name: nil, subject: nil, track: true)
      subject ||= Array(campaign.subject_lines).map(&:to_s).reject(&:blank?).sample.presence || campaign.brand_name.presence || campaign.brand
      html = personalize(campaign, qid, campaign.html_body, name: name, track: track)
      text = text_from_html(html)
      msg = Mailer.ext_email(email, subject: subject, html: html, text: text, from_alias: campaign.from_name).message
      msg = ::DigestCampaigns.apply_smtp_provider_constraints!(
        msg, only: Array(campaign.smtp_only_provider_ids), avoid: Array(campaign.smtp_avoid_provider_ids)
      )
      begin
        ::DigestCampaigns::DigestAppendData.process_domain_swap!(msg)
      rescue => e
        Rails.logger.warn("[digest-campaigns ext] domain swap failed: #{e.class}: #{e.message}")
      end
      Email::Sender.new(msg, EMAIL_TYPE).send
      [msg, subject]
    end

    # ---- events ----
    def self.log_event(qid, kind, request, link_no: nil)
      DB.exec(<<~SQL, q: qid, k: kind, n: link_no, ip: request.remote_ip.to_s[0, 64], ua: request.user_agent.to_s[0, 1000])
        INSERT INTO #{EVENTS} (queue_id, kind, link_no, ip, user_agent, created_at) VALUES (:q, :k, :n, :ip, :ua, NOW())
      SQL
    rescue => e
      Rails.logger.warn("[digest-campaigns ext] event log failed: #{e.class}: #{e.message}")
    end

    def self.queue_row(qid)
      DB.query(<<~SQL, id: qid).first
        SELECT q.id, q.campaign_key, q.email, q.status, q.sent_at, q.unsubscribed_at, c.brand, c.brand_name, c.links
        FROM #{QUEUE} q LEFT JOIN #{CAMPAIGNS} c ON c.campaign_key = q.campaign_key WHERE q.id = :id
      SQL
    end

    def self.unsubscribe!(email:, brand:, campaign_key: nil, queue_id: nil, reason: "link", ip: nil, user_agent: nil)
      em = normalize_email(email) or raise ArgumentError, "bad email"
      b = brand.to_s.strip.presence || "*"
      DB.exec(<<~SQL, b: b, e: em, ck: campaign_key, q: queue_id, r: reason, ip: ip.to_s[0, 64].presence, ua: user_agent.to_s[0, 1000].presence)
        INSERT INTO #{UNSUBS} (brand, email, campaign_key, queue_id, reason, ip, user_agent, created_at)
        VALUES (:b, :e, :ck, :q, :r, :ip, :ua, NOW())
        ON CONFLICT (brand, email) DO NOTHING
      SQL
      DB.exec("UPDATE #{QUEUE} SET unsubscribed_at = COALESCE(unsubscribed_at, NOW()), updated_at = NOW() WHERE id = :q", q: queue_id) if queue_id
      # anything still queued for this address and brand is skipped from now on
      DB.exec(<<~SQL, e: em, b: b)
        UPDATE #{QUEUE} q SET status = 'skipped_unsubscribed', updated_at = NOW()
        WHERE q.email = :e AND q.status = 'queued'
          AND (:b = '*' OR EXISTS (SELECT 1 FROM #{CAMPAIGNS} c WHERE c.campaign_key = q.campaign_key AND c.brand = :b))
      SQL
      true
    end

    # ---- stats ----
    def self.stats(campaign_key: nil)
      where = campaign_key ? "WHERE q.campaign_key = :k" : ""
      DB.query(<<~SQL, k: campaign_key).map(&:to_h)
        SELECT q.campaign_key, c.brand, c.send_at, c.enabled,
          count(*)::int AS queued_total,
          count(*) FILTER (WHERE q.status = 'queued')::int AS waiting,
          count(*) FILTER (WHERE q.status = 'sent')::int AS sent,
          count(*) FILTER (WHERE q.status = 'failed')::int AS failed,
          count(*) FILTER (WHERE q.status LIKE 'skipped%')::int AS skipped,
          count(*) FILTER (WHERE q.opened_at IS NOT NULL)::int AS opened,
          count(*) FILTER (WHERE q.clicked_at IS NOT NULL)::int AS clicked,
          -- clicks more than 2 minutes after the send (mail scanners click within seconds)
          count(*) FILTER (WHERE q.clicked_at IS NOT NULL AND EXISTS (SELECT 1 FROM #{EVENTS} ev WHERE ev.queue_id = q.id AND ev.kind = 'click' AND ev.created_at > q.sent_at + interval '2 minutes'))::int AS clicked_after_2min,
          COALESCE(sum(q.clicks), 0)::int AS clicks,
          count(*) FILTER (WHERE q.unsubscribed_at IS NOT NULL)::int AS unsubscribed,
          count(*) FILTER (WHERE q.status = 'sent' AND EXISTS (SELECT 1 FROM esp_webhook_events e WHERE lower(e.recipient_email) = q.email
                             AND e.event_type IN ('bounce', 'blocked', 'dropped') AND e.received_at >= q.sent_at))::int AS bounced,
          count(*) FILTER (WHERE q.status = 'sent' AND EXISTS (SELECT 1 FROM esp_webhook_events e WHERE lower(e.recipient_email) = q.email
                             AND e.event_type = 'complaint' AND e.received_at >= q.sent_at))::int AS complaints,
          min(q.sent_at) AS first_sent, max(q.sent_at) AS last_sent
        FROM #{QUEUE} q LEFT JOIN #{CAMPAIGNS} c ON c.campaign_key = q.campaign_key
        #{where}
        GROUP BY q.campaign_key, c.brand, c.send_at, c.enabled
        ORDER BY min(q.created_at) DESC
      SQL
    end
  end
end
