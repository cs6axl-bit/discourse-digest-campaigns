# frozen_string_literal: true

# Public endpoints of external sends (1.14.0). Plain ActionController::Base: no login, no forum layout, no CSRF (the signed
# token in the URL is the only authorisation and it only works for its own recipient).
#   GET  /dcx/u/:token       unsubscribe page with a button (link scanners open GET links; only the button POST unsubscribes)
#   POST /dcx/u/:token       records the unsubscribe for the campaign's brand, shows the confirmation
#   GET  /dcx/c/:token       logs the click, 302 to the original link (links stored on the campaign, never taken from the URL)
#   GET  /dcx/o/:token.gif   logs the open, 1x1 gif
module ::DigestCampaigns
  class ExtPublicController < ::ActionController::Base
    skip_forgery_protection

    GIF = Base64.decode64("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7").freeze

    def unsubscribe_page
      row = row_for("u") or return not_found
      ::DigestCampaigns::External.log_event(row.id, "unsub_view", request)
      render html: page(row, done: row.unsubscribed_at.present?).html_safe, layout: false
    end

    def unsubscribe
      row = row_for("u") or return not_found
      ::DigestCampaigns::External.unsubscribe!(
        email: row.email, brand: row.brand.presence || "*", campaign_key: row.campaign_key, queue_id: row.id,
        reason: "link", ip: request.remote_ip, user_agent: request.user_agent
      )
      ::DigestCampaigns::External.log_event(row.id, "unsub", request)
      render html: page(row, done: true).html_safe, layout: false
    end

    def click
      m = params[:token].to_s.match(/\A(\d+)-(\d+)-([0-9a-f]{20})\z/)
      return not_found unless m && ::DigestCampaigns::External.valid?("c#{m[1]}-#{m[2]}", m[3])
      row = ::DigestCampaigns::External.queue_row(m[1].to_i) or return not_found
      links = row.links.is_a?(String) ? (JSON.parse(row.links) rescue []) : Array(row.links)
      url = links[m[2].to_i].to_s
      return not_found unless url.match?(%r{\Ahttps?://}i)
      ::DigestCampaigns::External.log_event(row.id, "click", request, link_no: m[2].to_i)
      DB.exec("UPDATE #{::DigestCampaigns::External::QUEUE} SET clicks = clicks + 1, clicked_at = COALESCE(clicked_at, NOW()) WHERE id = :id", id: row.id)
      redirect_to url, allow_other_host: true, status: 302
    end

    def open
      m = params[:token].to_s.match(/\A(\d+)-([0-9a-f]{20})\z/)
      if m && ::DigestCampaigns::External.valid?("o#{m[1]}", m[2])
        ::DigestCampaigns::External.log_event(m[1].to_i, "open", request)
        DB.exec("UPDATE #{::DigestCampaigns::External::QUEUE} SET opens = opens + 1, opened_at = COALESCE(opened_at, NOW()) WHERE id = :id", id: m[1].to_i)
      end
      response.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
      send_data GIF, type: "image/gif", disposition: "inline"
    end

    private

    def row_for(kind)
      m = params[:token].to_s.match(/\A(\d+)-([0-9a-f]{20})\z/)
      return nil unless m && ::DigestCampaigns::External.valid?("#{kind}#{m[1]}", m[2])
      ::DigestCampaigns::External.queue_row(m[1].to_i)
    end

    def not_found
      render plain: "Not found", status: 404
    end

    def mask(email)
      local, domain = email.to_s.split("@", 2)
      "#{local.to_s[0]}***@#{domain}"
    end

    def page(row, done:)
      h = ->(s) { ERB::Util.html_escape(s.to_s) }
      brand = row.brand_name.presence || row.brand.presence || "these emails"
      body =
        if done
          "<h1>You're unsubscribed</h1><p>#{h.(mask(row.email))} will no longer receive emails from #{h.(brand)}.</p>"
        else
          "<h1>Unsubscribe</h1><p>Stop emails from #{h.(brand)} to #{h.(mask(row.email))}?</p>" \
            "<form method=\"post\" action=\"#{h.(request.path)}\"><button type=\"submit\">Unsubscribe</button></form>"
        end
      <<~HTML
        <!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="robots" content="noindex,nofollow"><title>Unsubscribe</title>
        <style>body{margin:0;font-family:-apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif;background:#f4f5f7;color:#1f2328}
        main{max-width:460px;margin:12vh auto;background:#fff;border-radius:12px;padding:36px 32px;box-shadow:0 2px 12px rgba(0,0,0,.08);text-align:center}
        h1{font-size:22px;margin:0 0 12px}p{font-size:16px;line-height:1.5;color:#444}
        button{margin-top:18px;font-size:16px;padding:12px 28px;border:0;border-radius:8px;background:#1f2328;color:#fff;cursor:pointer}</style>
        </head><body><main>#{body}</main></body></html>
      HTML
    end
  end
end
