# frozen_string_literal: true

# External sends (1.14.0): sends claimed rows. Re-checks the unsubscribe / suppression rules right before each send.
module Jobs
  class DigestCampaignExtSendBatch < ::Jobs::Base
    sidekiq_options queue: "default"

    def execute(args)
      return unless ::DigestCampaigns::External.enabled?
      ext = ::DigestCampaigns::External
      ids = Array(args[:queue_ids]).map(&:to_i).select(&:positive?)
      return if ids.empty?

      rate_key = ::DigestCampaigns.redis_rate_key(::DigestCampaigns.minute_bucket_key)
      Discourse.redis.expire(rate_key, 120)
      campaigns = {}

      ids.each do |qid|
        row = DB.query(<<~SQL, id: qid).first
          SELECT q.id, q.campaign_key, q.email, q.status, q.attempts,
                 (SELECT ct.name FROM #{ext::CONTACTS} ct WHERE ct.email = q.email AND ct.name IS NOT NULL ORDER BY ct.id LIMIT 1) AS name
          FROM #{ext::QUEUE} q WHERE q.id = :id
        SQL
        next if row.nil? || row.status != "processing"

        campaign = (campaigns[row.campaign_key] ||= ::DigestCampaigns::ExtCampaign.find_by(campaign_key: row.campaign_key))
        if campaign.nil?
          set_status(qid, "failed", "campaign not found")
          next
        end
        unless campaign.enabled
          DB.exec("UPDATE #{ext::QUEUE} SET status = 'queued', locked_at = NULL, attempts = GREATEST(attempts - 1, 0), updated_at = NOW() WHERE id = :id", id: qid)
          next
        end

        if (why = ext.suppressed_reason(row.email, campaign.brand))
          set_status(qid, "skipped_#{why}", nil)
          next
        end

        begin
          msg, subject = ext.deliver!(campaign, qid, row.email, name: row.name)
          if (blocked = ::DigestCampaigns.smtp_constraints_block_reason(msg))
            set_status(qid, "failed", "Not sent: #{blocked}")
            next
          end
          Discourse.redis.incr(rate_key)
          DB.exec(<<~SQL, id: qid, s: subject.to_s[0, 1000])
            UPDATE #{ext::QUEUE} SET status = 'sent', sent_at = NOW(), subject = :s, locked_at = NULL, last_error = NULL, updated_at = NOW()
            WHERE id = :id
          SQL
        rescue => e
          max = [SiteSetting.digest_campaigns_max_send_attempts.to_i, 1].max
          if row.attempts.to_i < max
            DB.exec(<<~SQL, id: qid, err: "#{e.class}: #{e.message}"[0, 2000], at: Time.zone.now + SiteSetting.digest_campaigns_retry_delay_minutes.to_i.minutes)
              UPDATE #{ext::QUEUE} SET status = 'queued', locked_at = NULL, not_before = :at, last_error = :err, updated_at = NOW() WHERE id = :id
            SQL
          else
            set_status(qid, "failed", "#{e.class}: #{e.message}")
          end
        end
      end
    end

    private

    def set_status(id, status, err)
      DB.exec(<<~SQL, id: id, s: status.to_s[0, 32], err: err.to_s[0, 2000].presence)
        UPDATE #{::DigestCampaigns::External::QUEUE} SET status = :s, locked_at = NULL, last_error = :err, updated_at = NOW() WHERE id = :id
      SQL
    end
  end
end
