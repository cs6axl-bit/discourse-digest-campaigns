# frozen_string_literal: true

# External sends (1.14.0): every minute, claim due rows of enabled external campaigns. Uses the SAME per-minute budget as
# forum campaigns (redis counter digest_campaigns:sent:<minute>, setting digest_campaigns_target_per_minute) and never more
# than digest_campaigns_ext_per_minute itself, so external mail can't raise the total send speed.
module Jobs
  class DigestCampaignExtPoller < ::Jobs::Scheduled
    every 1.minute
    sidekiq_options queue: "default"

    def execute(_args)
      return unless ::DigestCampaigns::External.enabled?

      q = ::DigestCampaigns::External::QUEUE
      c = ::DigestCampaigns::External::CAMPAIGNS
      stale = SiteSetting.digest_campaigns_processing_stale_minutes.to_i
      if stale > 0
        DB.exec(<<~SQL, before: Time.zone.now - stale.minutes)
          UPDATE #{q} SET status = 'queued', locked_at = NULL, updated_at = NOW()
          WHERE status = 'processing' AND locked_at < :before
        SQL
      end

      total = SiteSetting.digest_campaigns_target_per_minute.to_i
      used = Discourse.redis.get(::DigestCampaigns.redis_rate_key(::DigestCampaigns.minute_bucket_key)).to_i
      room = [SiteSetting.digest_campaigns_ext_per_minute.to_i, total - used].min
      return if room <= 0

      ids = DB.query(<<~SQL, limit: room, now: Time.zone.now).map { |r| r.id.to_i }
        WITH picked AS (
          SELECT qq.id FROM #{q} qq
          JOIN #{c} cc ON cc.campaign_key = qq.campaign_key AND cc.enabled
          WHERE qq.status = 'queued' AND (qq.not_before IS NULL OR qq.not_before <= :now)
          ORDER BY qq.not_before NULLS FIRST, qq.id
          LIMIT :limit
          FOR UPDATE OF qq SKIP LOCKED
        )
        UPDATE #{q} x SET status = 'processing', locked_at = NOW(), attempts = x.attempts + 1, updated_at = NOW()
        FROM picked WHERE x.id = picked.id
        RETURNING x.id AS id
      SQL
      return if ids.empty?

      ids.each_slice(25) { |slice| Jobs.enqueue(:digest_campaign_ext_send_batch, queue_ids: slice) }
    end
  end
end
