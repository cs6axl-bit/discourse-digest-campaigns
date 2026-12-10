# frozen_string_literal: true

require "uri"
require "base64"
require "securerandom"
require "erb"

begin
  require "nokogiri"
rescue LoadError
  Nokogiri = nil
end

module ::DigestCampaigns
  # ============================================================
  # Campaign-only port of: digest-append3-links-and-trim-excerpt v1.7.9
  # PLUS: campaign-only excerpt trimming control:
  #   - digest_campaigns_trim_excerpts_enabled (bool)
  #   - digest_campaigns_trim_excerpts_ignore_first_n_topics (int, default 1)
  #
  # PLUS: campaign-only subject + preheader:
  #   - subject = first topic title (smart-trimmed to 200 with …)
  #   - preheader = first 200 chars of first topic body (smart-trimmed with …)
  #
  # PLUS: remove "Since your last visit" / counts for campaigns:
  #   - @since = nil
  #   - @counts = []
  # ============================================================
  module DigestAppendData
    ENABLE_LINK_REWRITE = true

    # Rewrite links inside post bodies (excerpts) to /content?u=<base64url(url)>
    ENABLE_CONTENT_REDIRECTOR_FOR_POST_BODY_LINKS = true
    CONTENT_REDIRECTOR_PATH  = "/content"
    CONTENT_REDIRECTOR_PARAM = "u"

    # Append tracking params to FINAL destination URL BEFORE encoding (post-body links only)
    ENABLE_APPEND_TRACKING_PARAMS_TO_POST_BODY_LINKS = true
    TRACKING_PARAMS_TO_APPEND = ["aff_sub2", "subid2"]

    # Also append email_id as a separate param on the FINAL destination URL (pre-encoding)
    ENABLE_APPEND_EMAIL_ID_TO_POST_BODY_LINKS = true
    POST_BODY_EMAIL_ID_PARAM = "email_id"

    ENABLE_TRIM_HTML_PART = true
    HTML_MAX_CHARS        = 300

    ENABLE_TRIM_TEXT_PART = true
    TEXT_MAX_CHARS        = 300

    # If true, when we trim an excerpt we ALSO remove any trailing HTML nodes
    # (images, tables, oneboxes, etc.) after the cut point.
    # If false, we remove ONLY trailing text nodes (images/objects may remain).
    ENABLE_TRIM_HTML_REMOVE_TRAILING_NODES = true

    HTML_EXCERPT_SELECTORS = [
      ".digest-post-excerpt",
      ".post-excerpt",
      ".excerpt",
      ".topic-excerpt",
      "div[itemprop='articleBody']"
    ]

    NEVER_TOUCH_HREF_SUBSTRINGS = [
      "/email/unsubscribe",
      "/my/preferences"
    ]

    TEXT_TOPIC_URL_REGEX = %r{(^|\s)(https?://\S+)?/t/[^ \n]+}i

    TEXT_NEVER_TRIM_KEYWORDS = [
      "unsubscribe",
      "/email/unsubscribe",
      "preferences",
      "/my/preferences"
    ]

    # Heading text that marks the start of the "Popular Posts" section.
    POPULAR_POSTS_MARKERS = [
      "popular posts",
      "popular topics"
    ]

    # ============================================================
    # Helpers
    # ============================================================

    # CHANGED:
    # email_id is now ALWAYS campaign-shaped (20 digits):
    #   "0000" + <campaign_id_digits_or_0> + "000" + <random_digits>
    #
    # Rules guaranteed:
    #   - starts with 4 zeros
    #   - contains another 3 consecutive zeros somewhere
    #   - has at least 7 zeros total (prefix + mid)
    #
    # If campaign_id missing/invalid -> uses "0" (so tests/drafts still follow the rules)
    # If campaign_id too long -> keep last digits to fit 20 total.
    def self.generate_email_id(campaign_id: nil)
      total_len = 20
      prefix = "0000"
      mid    = "000"

      cid = campaign_id.to_s.gsub(/\D+/, "") # digits only
      cid = "0" if cid.empty?

      # Must leave at least 1 random digit
      max_cid_len = total_len - (prefix.length + mid.length + 1)
      max_cid_len = 1 if max_cid_len < 1

      if cid.length > max_cid_len
        cid = cid[-max_cid_len, max_cid_len] # keep last digits
      end

      remaining = total_len - (prefix.length + cid.length + mid.length)
      remaining = 1 if remaining < 1

      # 2026-10-26: the random part never starts with "0". The send logger (digest-report2 + its PHP endpoint) reads the
      # campaign id up to the first "000" at index >= 7; for ids ending in 0 ("1070" + "000") that cut the id short
      # (logged as 107). With a non-zero first random digit the parsers can take the first "000" that is followed by a
      # non-zero digit, which is unambiguous.
      rnd = (SecureRandom.random_number(9 * 10**(remaining - 1)) + 10**(remaining - 1)).to_s
      (prefix + cid + mid + rnd)
    rescue
      # keep format even on failure
      ("0000" + "0" + "000" + SecureRandom.random_number(10**12).to_s.rjust(12, "0"))[0, 20]
    end

    def self.email_id_debug_enabled?
      SiteSetting.digest_campaigns_email_id_debug_enabled
    rescue
      false
    end

    def self.email_id_dlog(msg)
      return unless email_id_debug_enabled?
      Rails.logger.error(msg)
    rescue
      # ignore
    end

    def self.encoded_email(user)
      email = user&.email.to_s
      return "" if email.empty?
      Base64.urlsafe_encode64(email, padding: false)
    end

    # IMPORTANT: collapse ALL whitespace (including newlines) into spaces
    def self.normalize_spaces(s)
      s.to_s.gsub(/\s+/, " ").strip
    end

    def self.contains_any?(haystack, needles)
      h = haystack.to_s
      needles.any? { |n| h.include?(n) }
    end

    # Trim to min(max_chars, first newline if it occurs before max_chars).
    def self.smart_trim_plain(text, max_chars)
      raw = text.to_s.gsub(/\r\n?/, "\n")

      nl = raw.index("\n")
      linebreak_forced = nl && nl > 0 && nl < max_chars

      if linebreak_forced
        kept = raw[0, nl]
        kept_norm = normalize_spaces(kept)
        return kept_norm if kept_norm.empty?
        return kept_norm.end_with?("…") ? kept_norm : (kept_norm + "…")
      end

      full_norm = normalize_spaces(raw)
      return full_norm if full_norm.length <= max_chars

      limit = [max_chars - 1, 0].max
      cut = full_norm[0, limit]

      if (idx = cut.rindex(/\s/))
        cut = cut[0, idx]
      end

      cut = cut.rstrip
      return cut if cut.empty?
      cut.end_with?("…") ? cut : (cut + "…")
    rescue
      normalize_spaces(text)
    end

    def self.base64url_encode(s)
      Base64.urlsafe_encode64(s.to_s, padding: false)
    rescue
      ""
    end

    def self.make_content_redirector_url(final_url, base)
      token = base64url_encode(final_url)
      return nil if token.to_s.empty?
      "#{base}#{CONTENT_REDIRECTOR_PATH}?#{CONTENT_REDIRECTOR_PARAM}=#{token}"
    end

    def self.absolute_url_from_href(href, base)
      h = href.to_s.strip
      return nil if h.empty?
      return (base + h) if h.start_with?("/")
      h
    end

    def self.http_url?(url)
      u = URI.parse(url)
      u.is_a?(URI::HTTP) || u.is_a?(URI::HTTPS)
    rescue
      false
    end


    # ============================================================
    # Custom HTML campaigns: rewrite ALL <a href> links to /content?u=...
    # (append tracking params BEFORE encoding)
    # Controlled by SiteSetting.digest_campaigns_custom_html_content_redirect_enabled
    # ============================================================
    def self.rewrite_all_links_in_html_to_content_redirector(html, user, email_id, base)
      return html.to_s if html.to_s.empty?
      return html.to_s unless ENABLE_CONTENT_REDIRECTOR_FOR_POST_BODY_LINKS
      return html.to_s if user.nil?
      return html.to_s if email_id.to_s.empty?
      return html.to_s unless Nokogiri

      doc = Nokogiri::HTML(html.to_s)
      changed = false

      doc.css("a[href]").each do |a|
        href = a["href"].to_s.strip
        next if href.empty?
        next if href.start_with?("mailto:", "tel:", "sms:", "#")
        next if contains_any?(href, NEVER_TOUCH_HREF_SUBSTRINGS)

        abs0 = absolute_url_from_href(href, base)
        next if abs0.nil?
        next unless http_url?(abs0)

        # skip if it's already /content on our host
        begin
          u0 = URI.parse(abs0)
          b0 = URI.parse(base)
          if u0.host == b0.host && u0.path == CONTENT_REDIRECTOR_PATH
            next
          end
        rescue
        end

        final_dest =
          if ENABLE_APPEND_TRACKING_PARAMS_TO_POST_BODY_LINKS
            append_tracking_params(abs0, user.id, "99999", email_id)
          else
            abs0
          end

        redirect_abs = make_content_redirector_url(final_dest, base)
        next if redirect_abs.nil?

        a["href"] = redirect_abs
        changed = true
      end

      changed ? doc.to_html : html.to_s
    rescue
      html.to_s
    end

    # ============================================================
    # Domain swapping (post-process, after all other logic)
    # ============================================================

    def self.discourse_hostname
      h = nil

      begin
        h = Discourse.current_hostname
      rescue
        h = nil
      end

      if h.to_s.strip.blank?
        begin
          h = URI.parse(Discourse.base_url).host
        rescue
          h = nil
        end
      end

      if h.to_s.strip.blank?
        begin
          h = SiteSetting.force_hostname
        rescue
          h = nil
        end
      end

      h.to_s.strip
    rescue
      ""
    end

    def self.domain_swap_enabled?
      SiteSetting.digest_campaigns_domain_swap_enabled &&
        discourse_hostname.present? &&
        SiteSetting.digest_campaigns_domain_swap_targets.to_s.strip.present?
    rescue
      false
    end

    def self.domain_swap_html_links_enabled?
      SiteSetting.digest_campaigns_domain_swap_html_links_enabled
    rescue
      false
    end

    def self.domain_swap_text_links_enabled?
      SiteSetting.digest_campaigns_domain_swap_text_links_enabled
    rescue
      false
    end

    def self.domain_swap_everywhere_enabled?
      SiteSetting.digest_campaigns_domain_swap_everywhere_enabled
    rescue
      false
    end

    def self.domain_swap_headers_enabled?
      SiteSetting.digest_campaigns_domain_swap_headers_enabled
    rescue
      false
    end

    def self.domain_swap_message_id_enabled?
      SiteSetting.digest_campaigns_domain_swap_message_id_enabled
    rescue
      false
    end

    def self.parse_target_domains
      raw = SiteSetting.digest_campaigns_domain_swap_targets.to_s
      raw
        .split(/[\s,]+/)
        .map { |x| x.to_s.strip }
        .reject(&:blank?)
        .map { |h| h.sub(%r{\Ahttps?://}i, '').sub(%r{\A//}i, '').sub(%r{/.*\z}, '') }
        .reject(&:blank?)
        .uniq
    rescue
      []
    end

    def self.pick_target_domain(domains)
      ds = Array(domains).reject(&:blank?)
      return nil if ds.empty?
      ds[SecureRandom.random_number(ds.length)]
    rescue
      nil
    end

    def self.host_matches_origin?(host, origin)
      h = host.to_s.downcase
      o = origin.to_s.downcase
      return false if h.blank? || o.blank?
      h == o
    end

    def self.swap_url_host(url, origin_host, target_host)
      s = url.to_s
      return s if s.blank?
      return s if target_host.to_s.blank? || origin_host.to_s.blank?
      return s if s.start_with?("mailto:", "tel:", "sms:")

      protocol_relative = s.start_with?("//")
      parsed = nil
      begin
        parsed = URI.parse(protocol_relative ? ("https:" + s) : s)
      rescue
        return s
      end

      return s unless parsed.is_a?(URI::HTTP) || parsed.is_a?(URI::HTTPS)
      return s unless host_matches_origin?(parsed.host, origin_host)

      parsed.host = target_host.to_s
      out = parsed.to_s
      protocol_relative ? out.sub(%r{\Ahttps?:}i, "") : out
    rescue
      s
    end

    URL_LIKE_REGEX = %r{(?:(?:https?:)?//[^\s<>"]+)}i

    def self.swap_domains_in_text(text, origin_host, target_host)
      t = text.to_s
      return t if t.blank?
      t.gsub(URL_LIKE_REGEX) do |m|
        swap_url_host(m, origin_host, target_host)
      end
    rescue
      text.to_s
    end

    # Replace raw occurrences of the origin domain token (not just URLs).
    # Token-bounded, so we don't rewrite parts of other domains.
    def self.swap_domain_literal(text, origin_host, target_host)
      s = text.to_s
      return s if s.blank?
      return s if target_host.to_s.blank? || origin_host.to_s.blank?

      escaped = Regexp.escape(origin_host.to_s)
      re = /(?i)(?<![A-Za-z0-9.-])#{escaped}(?![A-Za-z0-9.-])/i
      s.gsub(re, target_host.to_s)
    rescue
      text.to_s
    end

    def self.swap_message_id_header_value(value, origin_host, target_host)
      v = value.to_s
      return v if v.blank?
      return v if target_host.to_s.blank? || origin_host.to_s.blank?

      escaped = Regexp.escape(origin_host.to_s)
      v.gsub(/<([^<>]*?)@#{escaped}>/i) { "<#{$1}@#{target_host}>" }
    rescue
      value.to_s
    end

    def self.process_domain_swap!(message)
      return if message.nil?
      return unless domain_swap_enabled?

      origin = discourse_hostname
      origin = origin.sub(%r{\Ahttps?://}i, '').sub(%r{\A//}i, '').sub(%r{/.*\z}, '')

      targets = parse_target_domains
      target = pick_target_domain(targets)
      return if origin.blank? || target.blank?

      # ---- HTML part ----
      begin
        if Nokogiri && message.respond_to?(:html_part) && message.html_part
          hp = message.html_part
          html = hp.body&.decoded.to_s
          if html.present?
            doc = Nokogiri::HTML(html)
            changed = false

            # (A) Swap link hosts in attributes
            if domain_swap_html_links_enabled?
              doc.css("*[href], *[src]").each do |node|
                %w[href src].each do |attr|
                  v = node[attr].to_s
                  next if v.blank?
                  nv = swap_url_host(v, origin, target)
                  next if nv == v
                  node[attr] = nv
                  changed = true
                end
              end
            end

            # (B) Everywhere: also swap raw domain occurrences in visible text + style attrs
            if domain_swap_everywhere_enabled?
              doc.xpath("//text()").each do |tn|
                next unless tn
                parent = tn.parent
                next if parent && %w[script style noscript].include?(parent.name.to_s.downcase)
                old = tn.text.to_s
                next if old.blank?
                nw = swap_domain_literal(old, origin, target)
                next if nw == old
                tn.content = nw
                changed = true
              end

              doc.css("*[style]").each do |node|
                old = node["style"].to_s
                next if old.blank?
                nw = swap_domain_literal(old, origin, target)
                next if nw == old
                node["style"] = nw
                changed = true
              end
            end

            hp.body = doc.to_html if changed
          end
        end
      rescue => e
        Rails.logger.warn("digest-campaigns domain swap HTML failed: #{e.class}: #{e.message}")
      end

      # ---- Text part ----
      begin
        if message.respond_to?(:text_part) && message.text_part
          tp = message.text_part
          txt = tp.body&.decoded.to_s
          if txt.present?
            out = txt
            out = swap_domains_in_text(out, origin, target) if domain_swap_text_links_enabled?
            out = swap_domain_literal(out, origin, target) if domain_swap_everywhere_enabled?
            tp.body = out if out != txt
          end
        end
      rescue => e
        Rails.logger.warn("digest-campaigns domain swap TEXT failed: #{e.class}: #{e.message}")
      end

      # ---- Headers (FIX: rewrite existing header fields IN-PLACE to avoid duplicates) ----
      begin
        if domain_swap_headers_enabled? && message.respond_to?(:header) && message.header
          header_keys = %w[
            List-Unsubscribe
            List-Unsubscribe-Post
            List-Help
            List-Archive
            List-Post
            List-Id
            List-Owner
            Feedback-ID
          ]

          header_keys.each do |hk|
            fields = message.header.fields.select { |f| f.name.to_s.casecmp?(hk) }
            next if fields.empty?

            fields.each do |f|
              v = f.value.to_s
              next if v.blank?
              out = swap_domains_in_text(v, origin, target)
              out = swap_domain_literal(out, origin, target) if domain_swap_everywhere_enabled?
              next if out == v
              f.value = out
            end
          end
        end
      rescue => e
        Rails.logger.warn("digest-campaigns domain swap headers failed: #{e.class}: #{e.message}")
      end

      # ---- Message-ID header (FIX: value-only + in-place; supports Message-Id variants) ----
      begin
        if domain_swap_message_id_enabled? && message.respond_to?(:header) && message.header
          # IMPORTANT:
          # Mail/ActionMailer can treat Message-ID specially (lazy generation / normalization).
          # To prevent our swap from being overwritten, set BOTH:
          #  - message.message_id (attribute)
          #  - the actual header field value in-place

          # Force generation if Mail hasn't created it yet
          begin
            _ = message.message_id
          rescue
            # ignore
          end

          # Accept common casings/variants
          fields = message.header.fields.select do |f|
            n = f.name.to_s
            n.casecmp?("Message-ID") || n.casecmp?("Message-Id")
          end

          fields = [message.header["Message-ID"]].compact if fields.blank? && message.header["Message-ID"]

          fields.each do |f|
            v = f.respond_to?(:value) ? f.value.to_s : f.to_s
            next if v.blank?

            out = swap_message_id_header_value(v, origin, target)
            next if out == v

            # Set header field in-place
            if f.respond_to?(:value=)
              f.value = out
            else
              message.header["Message-ID"] = out
            end

            # Also set the attribute so later normalization doesn't revert it
            begin
              message.message_id = out
            rescue
              # ignore
            end
          end
        end
      rescue => e
        Rails.logger.warn("digest-campaigns domain swap Message-ID failed: #{e.class}: #{e.message}")
      end
    rescue => e
      Rails.logger.warn("digest-campaigns domain swap wrapper failed: #{e.class}: #{e.message}")
      nil
    end

    # ============================================================
    # Topic ID extraction
    # ============================================================

    def self.extract_topic_id_from_href(href, base)
      h = href.to_s
      return nil if h.empty?
      return nil unless h.include?("/t/")

      path =
        if h.start_with?("/")
          h
        elsif h.start_with?(base)
          h.sub(base, "")
        else
          h
        end

      m = path.match(%r{/t/(?:[^/]+/)?(\d+)}i)
      m ? m[1] : nil
    rescue
      nil
    end

    # Try to infer "current digest topic id" for a given excerpt node.
    #
    # Strategy (cheap, robust):
    # 1) If any ancestor has data-topic-id / data-topicid / topic-id, use it.
    # 2) Look for the closest preceding p.digest-topic-name that has a /t/... link.
    # 3) As fallback, look for a preceding /t/... link anywhere (closest) and use that id.
    def self.topic_id_context_for_excerpt(node, base)
      return nil unless node

      # 1) ancestor attributes
      begin
        anc = node.at_xpath("ancestor-or-self::*[@data-topic-id or @data-topicid or @topic-id][1]")
        if anc
          v = anc["data-topic-id"] || anc["data-topicid"] || anc["topic-id"]
          vv = v.to_s.strip
          return vv if vv.match?(/^\d+$/)
        end
      rescue
        # ignore
      end

      # 2) closest preceding digest-topic-name
      begin
        a = node.at_xpath("preceding::p[contains(concat(' ', normalize-space(@class), ' '), ' digest-topic-name ')][1]//a[@href][1]")
        if a && a["href"]
          id = extract_topic_id_from_href(a["href"], base)
          return id if id
        end
      rescue
        # ignore
      end

      # 3) closest preceding /t/ anchor
      begin
        a2 = node.at_xpath("preceding::a[contains(@href, '/t/')][1]")
        if a2 && a2["href"]
          id2 = extract_topic_id_from_href(a2["href"], base)
          return id2 if id2
        end
      rescue
        # ignore
      end

      nil
    end

    # Build "userid-topicid-emailid" (topicid can be blank; keep the middle dash stable)
    def self.user_topic_email_value(user_id, topic_id_context, email_id)
      uid = user_id.to_s
      return "" if uid.empty?

      tid = topic_id_context.to_s # may be blank
      eid = email_id.to_s
      return "" if eid.empty?

      "#{uid}-#{tid}-#{eid}"
    end

    # ============================================================
    # URL normalization for broken affiliate URLs
    # ============================================================

    def self.normalize_query_stuck_in_path!(uri)
      return false unless uri
      return false if uri.query && !uri.query.to_s.empty?

      path = uri.path.to_s
      return false if path.empty?

      m = path.match(%r{^(.*?)/&([^#?]+)$})
      return false unless m

      tail = m[2].to_s
      return false unless tail.include?("=")

      uri.path = m[1].to_s + "/"
      uri.query = tail
      true
    rescue
      false
    end

    # ============================================================
    # Append tracking params (post-body links) BEFORE encoding into /content
    # ============================================================

    def self.append_tracking_params(url, user_id, topic_id_context, email_id)
      return url if url.to_s.empty?

      uri = URI.parse(url)
      return url unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)

      normalize_query_stuck_in_path!(uri)

      params = URI.decode_www_form(uri.query || "")

      if ENABLE_APPEND_EMAIL_ID_TO_POST_BODY_LINKS
        k = POST_BODY_EMAIL_ID_PARAM.to_s
        if !k.empty? && email_id.to_s != "" && !params.any? { |kk, _| kk == k }
          params << [k, email_id.to_s]
        end
      end

      val = user_topic_email_value(user_id, topic_id_context, email_id)

      params = with_widitrade_email_tag(params, user_id, topic_id_context, email_id)

      if val.empty?
        uri.query = URI.encode_www_form(with_clickbank_postback_ids(uri, params, user_id, email_id))
        return uri.to_s
      end

      TRACKING_PARAMS_TO_APPEND.each do |k|
        kk = k.to_s
        next if kk.empty?
        next if params.any? { |k2, _| k2 == kk }
        params << [kk, val]
      end

      uri.query = URI.encode_www_form(with_clickbank_postback_ids(uri, params, user_id, email_id))
      uri.to_s
    rescue
      url
    end

    # WidiTrade (2026-12-05): its event / sale postbacks pass back ONLY $widipub_custom1, so on WidiTrade links (any host, the
    # query has widipub_id=) set widipub_custom1 = "<user_id>-<topic_id or 0>-<email_id>" (replaces the campaign's link code).
    # The postback lands as key=<that>; Postgres trigger affiliate_postbacks_key_fill fills email_id / user_id and affstats.php
    # maps the email id back to its campaign, so scanner hits can be hidden and sales tied to one email. No ids → untouched.
    WIDITRADE_CUSTOM_PARAM = "widipub_custom1"

    def self.with_widitrade_email_tag(params, user_id, topic_id_context, email_id)
      return params unless params.any? { |k, _| k == "widipub_id" }
      uid = user_id.to_s
      eid = email_id.to_s
      tid = topic_id_context.to_s
      return params unless uid.match?(/\A\d{1,20}\z/) && eid.match?(/\A\d{1,30}\z/)
      tid = "0" unless tid.match?(/\A\d{1,20}\z/)
      params.reject { |k, _| k == WIDITRADE_CUSTOM_PARAM } + [[WIDITRADE_CUSTOM_PARAM, "#{uid}-#{tid}-#{eid}"]]
    rescue
      params
    end

    # ClickBank S2S postback attribution (2026-10-20). ClickBank only passes back hop-link params it knows:
    # extclid -> {extclid}, contact_id -> {contact_id}. On ClickBank hop links ONLY, add
    #   extclid    = email_id (20 digits; joins digest_sent_logs -> campaign, user, date)
    #   contact_id = user_id
    # unless the link already has them. Any other link, or any error: params returned untouched.
    ENABLE_CLICKBANK_POSTBACK_IDS = true
    CLICKBANK_HOP_HOST_RE = /(\A|\.)hop\.clickbank\.net\z/i

    # Everflow networks (GiddyUp gu-ecom.com, Orbio dsw0trk.com; 2026-10-21): their postbacks return sub1..sub5, so on
    # those tracking links ONLY add sub4 = email_id and sub5 = user_id (sub2 = email key in the link; sub1 is the owner's own
    # tracking for other traffic, read by the existing shopimaniac postbacks: never touch it).
    EVERFLOW_TRACKING_HOST_RE = /(\A|\.)(gu-ecom\.com|dsw0trk\.com)\z/i
    # 2026-10-31: DFO Performance uses many rotating tracking domains (dapidata.com, azncrush.com, …), so also match any
    # host by the Everflow tracking-link SHAPE: exactly two upper-case codes in the path, e.g. /25MZK5TX/HW59H7N/.
    EVERFLOW_TRACKING_PATH_RE = %r{\A/[A-Z0-9]{5,10}/[A-Z0-9]{5,10}/?\z}
    # 2026-11-17: Everflow DIRECT links (Orbio: the brand landing page itself, e.g. get-derila-ergo.com/...?vndr=evf&evf=1&offid=78&
    # affiliate_id=1412): the page's Everflow SDK reads offid / affiliate_id / sub1..sub5 from the URL, so they get sub4 / sub5 too.
    EVERFLOW_DIRECT_OFFID_RE = /(\A|&)offid=\d+(&|\z)/
    EVERFLOW_DIRECT_AFFID_RE = /(\A|&)affiliate_id=\d+(&|\z)/

    def self.everflow_direct_link?(uri)
      q = uri.query.to_s
      EVERFLOW_DIRECT_OFFID_RE.match?(q) && EVERFLOW_DIRECT_AFFID_RE.match?(q)
    end

    def self.everflow_tracking_link?(uri)
      EVERFLOW_TRACKING_HOST_RE.match?(uri.host.to_s) || EVERFLOW_TRACKING_PATH_RE.match?(uri.path.to_s) ||
        everflow_direct_link?(uri)
    end

    def self.with_clickbank_postback_ids(uri, params, user_id, email_id)
      return params unless ENABLE_CLICKBANK_POSTBACK_IDS
      if everflow_tracking_link?(uri)
        out = params.dup
        eid = email_id.to_s
        uid = user_id.to_s
        out << ["sub4", eid] if eid.match?(/\A[0-9A-Za-z_-]{1,100}\z/) && out.none? { |k, _| k == "sub4" }
        out << ["sub5", uid] if uid.match?(/\A\d{1,20}\z/) && out.none? { |k, _| k == "sub5" }
        return out
      end
      return params unless CLICKBANK_HOP_HOST_RE.match?(uri.host.to_s)
      out = params.dup
      eid = email_id.to_s
      uid = user_id.to_s
      out << ["extclid", eid] if eid.match?(/\A[0-9A-Za-z_-]{1,100}\z/) && out.none? { |k, _| k == "extclid" }
      out << ["contact_id", uid] if uid.match?(/\A\d{1,20}\z/) && out.none? { |k, _| k == "contact_id" }
      out
    rescue
      params
    end

    # ============================================================
    # "Popular Posts" boundary helpers (robust)
    # ============================================================

    def self.node_text_matches_popular?(node)
      t = normalize_spaces(node&.text).downcase
      return false if t.empty?
      POPULAR_POSTS_MARKERS.any? { |m| t.include?(m) }
    rescue
      false
    end

    def self.find_popular_marker_node(doc)
      return nil unless doc
      doc.css("h1,h2,h3,h4,h5,h6,strong,b,td,th,p,div,span").find do |n|
        node_text_matches_popular?(n)
      end
    rescue
      nil
    end

    def self.before_marker?(node, marker)
      return true unless marker
      node < marker
    rescue
      true
    end

    # ============================================================
    # Primary topic counting BEFORE Popular Posts (v1.6 fix)
    # ============================================================

    def self.primary_topic_count_before_popular(doc)
      return nil unless doc
      base   = Discourse.base_url
      marker = find_popular_marker_node(doc)

      keys = []

      doc.css("p.digest-topic-name").each do |p|
        next unless before_marker?(p, marker)

        a = p.at_css("a[href]")
        id = a ? extract_topic_id_from_href(a["href"], base) : nil

        title = normalize_spaces(p.text)
        if id
          keys << "id:#{id}"
        elsif !title.empty?
          keys << "t:#{title}"
        end
      end

      keys = keys.compact.uniq
      return keys.size if keys.any?

      ids = []
      doc.css("a[href]").each do |a|
        next unless before_marker?(a, marker)
        id = extract_topic_id_from_href(a["href"], base)
        ids << id if id
      end

      ids = ids.compact.uniq
      return ids.size if ids.any?

      nil
    rescue
      nil
    end

    # ============================================================
    # HTML trimming helpers
    # ============================================================

    def self.text_before_node(root, stop_node)
      out = +""
      root.traverse do |n|
        break if n == stop_node
        if n.text?
          out << n.text
          out << " "
        end
      end
      out
    rescue
      ""
    end

    def self.has_content_after_boundary?(boundary, root)
      cur = boundary
      while cur && cur != root
        sib = cur.next_sibling
        while sib
          if sib.element?
            return true
          elsif sib.text?
            return true unless normalize_spaces(sib.text).empty?
          end
          sib = sib.next_sibling
        end
        cur = cur.parent
      end
      false
    rescue
      true
    end

    def self.remove_following_siblings_up_to_root!(boundary, root)
      cur = boundary
      while cur && cur != root
        cur.xpath("following-sibling::node()").each(&:remove)
        cur = cur.parent
      end
      true
    rescue
      false
    end

    def self.end_node_for_kept_region(boundary)
      return boundary unless boundary
      last_desc = boundary.xpath(".//node()").to_a.last
      last_desc || boundary
    rescue
      boundary
    end

    def self.remove_text_nodes_after_end!(root, end_node)
      return false unless root && end_node
      root.xpath(".//text()[not(ancestor::script) and not(ancestor::style)]").each do |tn|
        next unless tn > end_node
        tn.remove
      end
      true
    rescue
      false
    end

    def self.trim_html_at_first_line_break!(node, max_chars)
      return false unless node

      br = node.at_css("br")
      if br
        before_len = normalize_spaces(text_before_node(node, br)).length
        if before_len > 0 && before_len < max_chars && has_content_after_boundary?(br, node)
          if ENABLE_TRIM_HTML_REMOVE_TRAILING_NODES
            remove_following_siblings_up_to_root!(br, node)
          else
            remove_text_nodes_after_end!(node, br)
          end
          br.remove
          return true
        end
      end

      boundary = node.at_css("p,li")
      if boundary
        kept_len = normalize_spaces(boundary.text).length
        if kept_len > 0 && kept_len < max_chars && has_content_after_boundary?(boundary, node)
          if ENABLE_TRIM_HTML_REMOVE_TRAILING_NODES
            remove_following_siblings_up_to_root!(boundary, node)
          else
            end_node = end_node_for_kept_region(boundary)
            remove_text_nodes_after_end!(node, end_node)
          end
          return true
        end
      end

      false
    rescue
      false
    end

    def self.trim_html_node_in_place!(node, max_chars)
      break_trimmed = trim_html_at_first_line_break!(node, max_chars)

      full_norm = normalize_spaces(node.text.to_s)
      return break_trimmed if full_norm.length <= max_chars

      text_nodes = node.xpath(".//text()[not(ancestor::script) and not(ancestor::style)]").to_a
      return break_trimmed if text_nodes.empty?

      budget = max_chars
      trimming_started = false

      text_nodes.each_with_index do |tn, idx|
        raw  = tn.text.to_s
        norm = normalize_spaces(raw)
        next if norm.empty?

        if !trimming_started
          if norm.length <= budget
            budget -= norm.length
            next
          end

          tn.content = smart_trim_plain(raw, budget)
          trimming_started = true

          if ENABLE_TRIM_HTML_REMOVE_TRAILING_NODES
            remove_following_siblings_up_to_root!(tn, node)
          else
            text_nodes[(idx + 1)..-1].to_a.each(&:remove)
          end

          break
        else
          tn.remove
        end
      end

      if break_trimmed && !trimming_started
        begin
          tn2 = node.xpath(".//text()[not(ancestor::script) and not(ancestor::style)]")
                    .to_a
                    .reverse
                    .find { |t| !normalize_spaces(t.text).empty? }
          if tn2
            s = tn2.text.to_s.rstrip
            tn2.content = s + "…" unless s.end_with?("…")
          end
        rescue
        end
      end

      trimming_started || break_trimmed
    rescue
      false
    end

    def self.protected_topic_ids_for_first_n(doc, ignore_n, base)
      ignore_n = ignore_n.to_i
      return {} if ignore_n <= 0
      ignore_n = 20 if ignore_n > 20

      marker = find_popular_marker_node(doc)

      excerpt_nodes =
        HTML_EXCERPT_SELECTORS
          .flat_map { |sel| doc.css(sel).to_a }
          .uniq

      seen = []
      excerpt_nodes.each do |node|
        next unless before_marker?(node, marker)

        tid = topic_id_context_for_excerpt(node, base).to_s
        next if tid.empty?
        next if seen.include?(tid)

        seen << tid
        break if seen.length >= ignore_n
      end

      out = {}
      seen.each { |tid| out[tid] = true }
      out
    rescue
      {}
    end

    def self.process_html_part!(message, user, email_id)
      return if message.nil?
      return unless ENABLE_LINK_REWRITE || ENABLE_TRIM_HTML_PART || ENABLE_CONTENT_REDIRECTOR_FOR_POST_BODY_LINKS

      html_part =
        if message.respond_to?(:html_part) && message.html_part
          message.html_part
        else
          message
        end

      body = html_part.body&.decoded
      return if body.nil? || body.empty?

      base = Discourse.base_url
      return unless Nokogiri

      dayofweek_val = encoded_email(user)
      doc = Nokogiri::HTML(body)
      changed = false

      primary_topic_count = primary_topic_count_before_popular(doc)
      skip_trim_all = (primary_topic_count == 1)
      do_trim = primary_topic_count.nil? ? true : (primary_topic_count > 1)

      if ENABLE_LINK_REWRITE
        doc.css("a[href]").each do |a|
          href = a["href"].to_s.strip
          next if href.empty?
          next if href.start_with?("mailto:", "tel:", "sms:", "#")

          is_relative = href.start_with?("/")
          is_internal = href.start_with?(base)
          next unless is_relative || is_internal

          next if contains_any?(href, NEVER_TOUCH_HREF_SUBSTRINGS)

          begin
            uri = URI.parse(is_relative ? (base + href) : href)
          rescue URI::InvalidURIError
            next
          end

          next unless uri.scheme.nil? || uri.scheme == "http" || uri.scheme == "https"

          params = URI.decode_www_form(uri.query || "")
          added = false

          unless params.any? { |k, _| k == "isdigest" }
            params << ["isdigest", "1"]
            added = true
          end

          unless params.any? { |k, _| k == "u" }
            params << ["u", user.id.to_s]
            added = true
          end

          if !dayofweek_val.empty? && !params.any? { |k, _| k == "dayofweek" }
            params << ["dayofweek", dayofweek_val]
            added = true
          end

          if email_id && !email_id.empty? && !params.any? { |k, _| k == "email_id" }
            params << ["email_id", email_id]
            added = true
          end

          next unless added

          uri.query = URI.encode_www_form(params)
          a["href"] = uri.to_s
          changed = true
        end
      end

      if ENABLE_CONTENT_REDIRECTOR_FOR_POST_BODY_LINKS
        excerpt_nodes =
          HTML_EXCERPT_SELECTORS
            .flat_map { |sel| doc.css(sel).to_a }
            .uniq

        excerpt_nodes.each do |node|
          topic_ctx = topic_id_context_for_excerpt(node, base)

          node.css("a[href]").each do |a|
            href = a["href"].to_s.strip
            next if href.empty?
            next if href.start_with?("mailto:", "tel:", "sms:", "#")
            next if contains_any?(href, NEVER_TOUCH_HREF_SUBSTRINGS)

            abs0 = absolute_url_from_href(href, base)
            next if abs0.nil?
            next unless http_url?(abs0)

            begin
              u0 = URI.parse(abs0)
              b0 = URI.parse(base)
              if u0.host == b0.host && u0.path == CONTENT_REDIRECTOR_PATH
                next
              end
            rescue
            end

            final_dest =
              if ENABLE_APPEND_TRACKING_PARAMS_TO_POST_BODY_LINKS
                append_tracking_params(abs0, user.id, topic_ctx, email_id)
              else
                abs0
              end

            redirect_abs = make_content_redirector_url(final_dest, base)
            next if redirect_abs.nil?

            a["href"] = redirect_abs
            changed = true
          end
        end
      end

      trim_enabled = (SiteSetting.digest_campaigns_trim_excerpts_enabled && ENABLE_TRIM_HTML_PART)

      if trim_enabled && !skip_trim_all && do_trim
        ignore_n = SiteSetting.digest_campaigns_trim_excerpts_ignore_first_n_topics.to_i
        protected = protected_topic_ids_for_first_n(doc, ignore_n, base)

        nodes =
          HTML_EXCERPT_SELECTORS
            .flat_map { |sel| doc.css(sel).to_a }
            .uniq

        nodes.each do |node|
          ctx = topic_id_context_for_excerpt(node, base).to_s
          next if protected[ctx]

          begin
            hrefs = node.css("a[href]").map { |x| x["href"].to_s }
            next if hrefs.any? { |h| contains_any?(h, NEVER_TOUCH_HREF_SUBSTRINGS) }
          rescue
            next
          end

          if trim_html_node_in_place!(node, HTML_MAX_CHARS)
            changed = true
          end
        end
      end

      html_part.body = doc.to_html if changed
    rescue => e
      Rails.logger.warn("digest-campaigns append+trim HTML process failed: #{e.class}: #{e.message}")
      nil
    end

    def self.count_topics_in_text_blocks(blocks)
      cutoff = blocks.find_index do |b|
        t = normalize_spaces(b).downcase
        POPULAR_POSTS_MARKERS.any? { |m| t.include?(m) }
      end

      scoped_text = cutoff ? blocks[0...cutoff].join("\n\n") : blocks.join("\n\n")
      ids = scoped_text.scan(%r{/t/(?:[^/\s]+/)?(\d+)}i).flatten.uniq
      ids.size
    rescue
      999
    end

    def self.extract_topic_id_from_text_block(block)
      m = block.to_s.match(%r{/t/(?:[^/\s]+/)?(\d+)}i)
      m ? m[1].to_s : ""
    rescue
      ""
    end

    def self.protected_topic_ids_for_text_first_n(blocks, ignore_n)
      ignore_n = ignore_n.to_i
      return {} if ignore_n <= 0
      ignore_n = 20 if ignore_n > 20

      cutoff = blocks.find_index do |b|
        t = normalize_spaces(b).downcase
        POPULAR_POSTS_MARKERS.any? { |m| t.include?(m) }
      end

      scoped = cutoff ? blocks[0...cutoff] : blocks

      seen = []
      scoped.each do |blk|
        tid = extract_topic_id_from_text_block(blk)
        next if tid.empty?
        next if seen.include?(tid)
        seen << tid
        break if seen.length >= ignore_n
      end

      out = {}
      seen.each { |tid| out[tid] = true }
      out
    rescue
      {}
    end

    def self.trim_digest_text_part!(message)
      return if message.nil?
      return unless SiteSetting.digest_campaigns_trim_excerpts_enabled
      return unless ENABLE_TRIM_TEXT_PART
      return unless message.respond_to?(:text_part) && message.text_part

      tp = message.text_part
      text = tp.body&.decoded
      return if text.nil? || text.empty?

      t = text.to_s.gsub(/\r\n?/, "\n")
      blocks = t.split(/\n{2,}/)

      topic_count = count_topics_in_text_blocks(blocks)
      return if topic_count <= 1

      ignore_n = SiteSetting.digest_campaigns_trim_excerpts_ignore_first_n_topics.to_i
      protected = protected_topic_ids_for_text_first_n(blocks, ignore_n)

      changed = false

      blocks.each_with_index do |blk, i|
        b = blk.to_s
        next if b.strip.empty?

        b_down = b.downcase
        next if TEXT_NEVER_TRIM_KEYWORDS.any? { |kw| b_down.include?(kw.downcase) }

        prev = (i > 0) ? blocks[i - 1].to_s : ""
        prev_has_topic_url = !!(prev =~ TEXT_TOPIC_URL_REGEX)
        next unless prev_has_topic_url

        prev_tid = extract_topic_id_from_text_block(prev)
        if !prev_tid.empty? && protected[prev_tid]
          next
        end

        b2 = b.to_s.gsub(/\r\n?/, "\n")
        nl = b2.index("\n")
        linebreak_forced = nl && nl > 0 && nl < TEXT_MAX_CHARS

        norm_len = normalize_spaces(b2).length
        need_trim = linebreak_forced || (norm_len > TEXT_MAX_CHARS)
        next unless need_trim

        blocks[i] = smart_trim_plain(b2, TEXT_MAX_CHARS)
        changed = true
      end

      tp.body = blocks.join("\n\n") if changed
    rescue => e
      Rails.logger.warn("digest-campaigns append+trim TEXT trim failed: #{e.class}: #{e.message}")
      nil
    end
  end

  module UserNotificationsExtension
    def self.plain_text_from_post(post)
      return "" if post.nil?

      # Prefer cooked HTML so images / uploads / oneboxes can be dropped cleanly.
      # (Using raw leaked markdown like "![logo](upload://...)" into the preheader.)
      cooked = post.respond_to?(:cooked) ? post.cooked.to_s.strip : ""

      text =
        if cooked.present? && Nokogiri
          doc = Nokogiri::HTML.fragment(cooked)
          doc.css("img, picture, video, audio, iframe, svg, script, style, aside.onebox, .lightbox-wrapper, .meta").remove
          doc.text.to_s
        else
          raw = post.respond_to?(:raw) ? post.raw.to_s : ""
          raw = cooked.gsub(/<[^>]+>/, " ") if raw.strip.empty?
          raw
            .gsub(/!\[[^\]]*\]\([^)]*\)/, " ")      # markdown images
            .gsub(/<img\b[^>]*>/i, " ")             # html images
            .gsub(/\[([^\]]*)\]\([^)]*\)/, '\1')    # markdown links -> link text
            .gsub(/<[^>]+>/, " ")
        end

      # Drop any bare URLs left over (upload://, http(s)://)
      text.gsub(%r{(?:https?|upload)://\S+}i, " ")
    rescue
      ""
    end

    def self.smart_trim_preview(text, max_chars)
      ::DigestCampaigns::DigestAppendData.smart_trim_plain(text.to_s, max_chars)
    rescue
      text.to_s[0, max_chars].to_s
    end

    def digest(user, opts = {})
      campaign_topic_ids = opts[:campaign_topic_ids]
      campaign_key = opts[:campaign_key]
      campaign_since = opts[:campaign_since]
      campaign_id = opts[:campaign_id] # NEW (must be passed from send job)

      custom_html_body = opts[:campaign_custom_html_body]
      preheader_line_1 = opts[:campaign_preheader_line_1]
      preheader_line_2 = opts[:campaign_preheader_line_2]

      subject_line_1 = opts[:campaign_subject_line_1]
      subject_line_2 = opts[:campaign_subject_line_2]
      subject_line_3 = opts[:campaign_subject_line_3]
      campaign_from_name = opts[:campaign_from_name]

      has_custom_html = custom_html_body.to_s.strip.present?

      if campaign_topic_ids.blank? && !has_custom_html
        return super(user, opts)
      end

      build_summary_for(user)

      @campaign_key = campaign_key.to_s
      @unsubscribe_key = UnsubscribeKey.create_key_for(@user, UnsubscribeKey::DIGEST_TYPE)

      @since = nil
      @counts = []

      topics_for_digest = []

      if !has_custom_html
        ids = Array(campaign_topic_ids).map(&:to_i).select { |x| x > 0 }.uniq
        topics = Topic.where(id: ids).includes(:category, :user, :first_post).to_a
        by_id = topics.index_by(&:id)
        topics_for_digest = ids.map { |id| by_id[id] }.compact
      end

      first_topic = topics_for_digest.first
      first_post  = first_topic&.first_post

      # Optional: up to 3 subject line variants (random per recipient)
      subject_candidates =
        [subject_line_1, subject_line_2, subject_line_3]
          .map { |x| x.to_s.strip }
          .reject(&:blank?)

      if !has_custom_html
        popular_n = SiteSetting.digest_topics.to_i
        popular_n = 0 if popular_n < 0
        popular_n = 1 if popular_n == 0 && topics_for_digest.present?

        @popular_topics = topics_for_digest[0, popular_n] || []
        @other_new_for_you =
          if topics_for_digest.size > popular_n
            topics_for_digest[popular_n..-1] || []
          else
            []
          end

        @popular_posts = ::DigestCampaigns.fetch_random_popular_posts(3)

        # 2026-11-17: newer Discourse digest templates read @localized_topic_titles / @localized_posts (digest_topic_title,
        # digest_post_cooked) and @digest_best_posts; the stock digest sets them in prepare_digest_localizations, this
        # topic-set path never did → "undefined method '[]' for nil" on every topic-set campaign. Same setup as core.
        @digest_best_posts = @popular_topics.compact.to_h { |t| [t.id, t.best_post] } rescue {}
        if respond_to?(:prepare_digest_localizations, true)
          begin
            prepare_digest_localizations(user, topics_for_digest)
          rescue => e
            Rails.logger.warn("[digest_campaigns] prepare_digest_localizations failed: #{e.class}: #{e.message}")
          end
        end
        @localized_topic_titles ||= {}
        @localized_posts ||= {}

        @excerpts = {}
        @popular_topics.each do |t|
          next if t&.first_post.blank?
          next if t.first_post.user_deleted
          @excerpts[t.first_post.id] = email_excerpt(t.first_post.cooked, t.first_post)
        end

        @popular_posts.each do |p|
          next if p.blank?
          next if p.user_deleted
          @excerpts[p.id] = email_excerpt(p.cooked, p)
        end
      end

      if subject_candidates.present?
        subject = ::DigestCampaigns::UserNotificationsExtension.smart_trim_preview(subject_candidates.sample, 200)

        if has_custom_html
          ph_lines = [preheader_line_1, preheader_line_2].map { |x| x.to_s.strip }.reject(&:blank?)
          @preheader_text = ph_lines.first || "Campaign"
        elsif first_topic
          preview = ::DigestCampaigns::UserNotificationsExtension.plain_text_from_post(first_post)
          preview = ::DigestCampaigns::DigestAppendData.normalize_spaces(preview)
          preview = first_topic.title.to_s.strip if preview.blank?
          preview = ::DigestCampaigns::UserNotificationsExtension.smart_trim_preview(preview, 200)
          @preheader_text = preview
        else
          @preheader_text = "Campaign Digest"
        end

      elsif has_custom_html
        prefix = SiteSetting.digest_campaigns_subject_prefix.to_s.strip
        prefix = "[Campaign Digest]" if prefix.blank?
        subject = prefix

        ph_lines = [preheader_line_1, preheader_line_2].map { |x| x.to_s.strip }.reject(&:blank?)
        @preheader_text = ph_lines.first || "Campaign"
      elsif first_topic
        subj = first_topic.title.to_s.strip
        subject = ::DigestCampaigns::UserNotificationsExtension.smart_trim_preview(subj, 200)

        preview = ::DigestCampaigns::UserNotificationsExtension.plain_text_from_post(first_post)
        preview = ::DigestCampaigns::DigestAppendData.normalize_spaces(preview)
        preview = first_topic.title.to_s.strip if preview.blank?
        preview = ::DigestCampaigns::UserNotificationsExtension.smart_trim_preview(preview, 200)
        @preheader_text = preview
      else
        base_subject =
          I18n.t(
            "user_notifications.digest.subject_template",
            email_prefix: @email_prefix,
            date: short_date(Time.now)
          )
        prefix = SiteSetting.digest_campaigns_subject_prefix.to_s.strip
        prefix = "[Campaign Digest]" if prefix.blank?
        subject = "#{prefix} - #{base_subject}".strip

        @preheader_text = "Campaign Digest"
      end

      # RAW HTML mode (1.13.0, owner 2026-12-10, for the Jungle Labs emails): a custom HTML body that contains the marker
      # <!--dc:raw--> is sent exactly as written: no forum logo, no dividers, no visible preheader lines, no unsubscribe block.
      # The only change is that every {{unsubscribe_url}} in it becomes this recipient's unsubscribe URL, so the email's own
      # footer can carry the link (the List-Unsubscribe header is still added by build_email). Link tracking params and the
      # domain swap below still run as for every campaign.
      raw_html = has_custom_html && custom_html_body.to_s.include?("<!--dc:raw-->")

      html =
        if raw_html
          raw_unsub_url = "#{Discourse.base_url}/email/unsubscribe/#{@unsubscribe_key}"
          custom_html_body.to_s.gsub("<!--dc:raw-->", "").gsub("{{unsubscribe_url}}", ERB::Util.html_escape(raw_unsub_url))
        elsif has_custom_html
          # -------------------------------------------------
          # HTML-body campaigns wrapper
          # -------------------------------------------------

          # Build an unsubscribe block explicitly.
          # NOTE: "%{unsubscribe_instructions}" only interpolates inside translated email templates;
          # when using html_override it will NOT be replaced.
          unsub_url = "#{Discourse.base_url}/email/unsubscribe/#{@unsubscribe_key}"
          hostname = Discourse.current_hostname.to_s

          unsub_text = ""
          unsub_link_text = "Unsubscribe"

          if SiteSetting.respond_to?(:digest_campaigns_html_unsubscribe_text)
            unsub_text = SiteSetting.digest_campaigns_html_unsubscribe_text.to_s.strip
          end
          if SiteSetting.respond_to?(:digest_campaigns_html_unsubscribe_link_text)
            unsub_link_text = SiteSetting.digest_campaigns_html_unsubscribe_link_text.to_s.strip
          end

          unsub_text = "To stop receiving these emails, click:" if unsub_text.blank?
          unsub_link_text = "Unsubscribe" if unsub_link_text.blank?

          unsub_font_size = 12
          begin
            v = SiteSetting.digest_campaigns_unsubscribe_font_size.to_i
            unsub_font_size = v if v >= 8 && v <= 40
          rescue
            unsub_font_size = 12
          end

          unsub_link_font_size = 12
          begin
            v = SiteSetting.digest_campaigns_unsubscribe_link_font_size.to_i
            unsub_link_font_size = v if v >= 8 && v <= 40
          rescue
            unsub_link_font_size = 12
          end

          unsub_line_breaks = 2
          begin
            v = SiteSetting.digest_campaigns_unsub_line_breaks.to_i
            unsub_line_breaks = v if v >= 0 && v <= 20
          rescue
            unsub_line_breaks = 2
          end
          unsub_br_padding = "<br />" * unsub_line_breaks

          unsub_html = <<~HTML
            <div style="line-height:1.4; padding: 10px 0; text-align:center;">
              <span style="font-size:#{unsub_font_size}px;">#{ERB::Util.html_escape(unsub_text)}</span> <a href="#{ERB::Util.html_escape(unsub_url)}" style="font-size:#{unsub_link_font_size}px; text-decoration:underline; font-weight:normal;">#{ERB::Util.html_escape(unsub_link_text)}</a>
            </div>
          HTML

          # Logo URL selection:
          # 1) explicit override via SiteSetting.digest_campaigns_html_logo_image_url
          # 2) fall back to common Discourse logo settings
          logo_url = nil
          begin
            v = SiteSetting.digest_campaigns_html_logo_image_url.to_s.strip
            logo_url = v if v.present?
          rescue
            logo_url = nil
          end

          if logo_url.blank?
            candidates = %i[email_logo_url logo_small_url logo_url logo_small logo]
            candidates.each do |k|
              next unless SiteSetting.respond_to?(k)
              v = SiteSetting.public_send(k).to_s.strip
              next if v.blank?
              logo_url = v
              break
            end
          end

          # Ensure absolute URL for images
          if logo_url.present? && logo_url.start_with?("/")
            logo_url = Discourse.base_url + logo_url
          end

          ph1 = preheader_line_1.to_s.strip
          ph2 = preheader_line_2.to_s.strip

          # Font size for the optional 1-2 preheader lines (admin setting)
          ph_font_size = 13
          begin
            ph_font_size = SiteSetting.digest_campaigns_html_preheader_font_size.to_i
          rescue
            ph_font_size = 13
          end
          ph_font_size = 13 if ph_font_size <= 0
          ph_font_size = 8 if ph_font_size < 8
          ph_font_size = 40 if ph_font_size > 40

          ph_bold = false
          begin
            ph_bold = SiteSetting.digest_campaigns_html_preheader_bold
          rescue
            ph_bold = false
          end

          ph_underline = false
          begin
            ph_underline = SiteSetting.digest_campaigns_html_preheader_underline
          rescue
            ph_underline = false
          end

          ph_text_style = +""
          ph_text_style << "font-weight:bold;" if ph_bold
          ph_text_style << "text-decoration:underline;" if ph_underline

          home_url = Discourse.base_url

          # Wrapper format:
          # logo (clickable, points to Discourse base_url)
          # divider
          # optional preheader lines
          # divider
          # custom html body
          # divider
          # unsubscribe block
          <<~HTML
            <div style="max-width: 600px; margin: 0 auto;">
              #{logo_url.present? ? "<div style=\"text-align:center; padding: 10px 0;\"><a href=\"#{ERB::Util.html_escape(home_url)}\" style=\"text-decoration:none;\"><img src=\"#{ERB::Util.html_escape(logo_url)}\" alt=\"\" style=\"max-width: 250px; height: auto; border:0;\" /></a></div>" : ""}
              <hr style="border:0; border-top:1px solid #e6e6e6; margin: 10px 0;" />
              #{(ph1.present? || ph2.present?) ? "<div style=\"font-size: #{ph_font_size}px; color:#000; line-height: 1.4; padding: 6px 0; text-align:center; #{ph_text_style}\">#{ph1.present? ? "<div>#{ERB::Util.html_escape(ph1)}</div>" : ""}#{ph2.present? ? "<div>#{ERB::Util.html_escape(ph2)}</div>" : ""}</div><hr style=\"border:0; border-top:1px solid #e6e6e6; margin: 10px 0;\" />" : ""}
              <div style="padding: 6px 0;">
                #{custom_html_body}
              </div>
              #{unsub_br_padding}
              <hr style="border:0; border-top:1px solid #e6e6e6; margin: 10px 0;" />
              #{unsub_html}
            </div>
          HTML
        else
          render_to_string(template: "user_notifications/digest", formats: [:html])
        end

      # No campaign key in anything the recipient can see (owner 2026-11-02): the key stays in the logs only.
      lines = []
      if has_custom_html
        # Plain-text fallback for custom HTML
        txt = custom_html_body.to_s
        # full HTML documents (raw mode): keep CSS / title / scripts out of the text part
        txt = txt.gsub(%r{<head\b.*?</head>}mi, " ").gsub(%r{<(style|script)\b.*?</\1>}mi, " ")
        if Nokogiri
          txt = Nokogiri::HTML(txt).text.to_s
        else
          txt = txt.gsub(/<[^>]+>/, " ")
        end
        txt = ::DigestCampaigns::DigestAppendData.normalize_spaces(txt)
        txt = ::DigestCampaigns::UserNotificationsExtension.smart_trim_preview(txt, 1200)
        lines << txt if txt.present?
      else
        lines << ""
        if topics_for_digest.empty?
          lines << "(No topics)"
        else
          lines << "Topics:"
          topics_for_digest.each_with_index do |t, i|
            lines << "#{i + 1}. #{t.title} - #{Discourse.base_url}/t/#{t.slug}/#{t.id}"
          end
        end
      end
      lines << ""
      lines << "Unsubscribe: #{Discourse.base_url}/email/unsubscribe/#{@unsubscribe_key}"
      text_body = lines.join("\n")

      # Generate a campaign-shaped email_id (20 digits) once per recipient.
      # Used for tracking param appends + /content redirect encoding.
      email_id = ::DigestCampaigns::DigestAppendData.generate_email_id(campaign_id: campaign_id)

      # Optional: rewrite ALL links in custom HTML body campaigns to /content?u=...
      if has_custom_html && SiteSetting.respond_to?(:digest_campaigns_custom_html_content_redirect_enabled) &&
           SiteSetting.digest_campaigns_custom_html_content_redirect_enabled
        html = ::DigestCampaigns::DigestAppendData.rewrite_all_links_in_html_to_content_redirector(
          html,
          user,
          email_id,
          Discourse.base_url
        )
      end

      message = build_email(
        user.email,
        subject: subject,
        body: text_body,
        html_override: html,
        add_unsubscribe_link: true,
        unsubscribe_url: "#{Discourse.base_url}/email/unsubscribe/#{@unsubscribe_key}",
        topic_ids: topics_for_digest.map(&:id),
        post_ids: topics_for_digest.map { |t| t.first_post&.id }.compact
      )

      if campaign_from_name.to_s.strip.present?
        begin
          from_name_val = campaign_from_name.to_s.strip
          current_from = Array(message.from).first.to_s
          email_addr =
            if current_from.match?(/<(.+?)>/)
              current_from.match(/<(.+?)>/)[1]
            elsif current_from.include?("@")
              current_from.strip
            else
              SiteSetting.notification_email.to_s.strip.presence ||
                SiteSetting.support_email.to_s.strip
            end
          message[:from] = "#{from_name_val} <#{email_addr}>" if email_addr.present?
        rescue => e
          Rails.logger.warn("digest-campaigns from_name rewrite failed: #{e.class}: #{e.message}")
        end
      end

      begin
        ::DigestCampaigns::DigestAppendData.email_id_dlog(
          "digest-campaigns email_id=#{email_id} campaign_id=#{campaign_id.inspect} campaign_key=#{@campaign_key.inspect} user_id=#{user&.id}"
        )

        ::DigestCampaigns::DigestAppendData.process_html_part!(message, user, email_id)
        ::DigestCampaigns::DigestAppendData.trim_digest_text_part!(message)
        # MUST run last: swap domains after all other link/trim logic is finished.
        ::DigestCampaigns::DigestAppendData.process_domain_swap!(message)
      rescue => e
        Rails.logger.warn("digest-campaigns append+trim wrapper failed: #{e.class}: #{e.message}")
      end

      message
    end
  end
end
