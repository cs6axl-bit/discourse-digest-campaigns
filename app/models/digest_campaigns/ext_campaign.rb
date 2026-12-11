# frozen_string_literal: true

module DigestCampaigns
  # External-send campaign (1.14.0), see lib/digest_campaigns/external.rb
  class ExtCampaign < ActiveRecord::Base
    self.table_name = ::DigestCampaigns::External::CAMPAIGNS

    validates :campaign_key, presence: true, uniqueness: true
    validates :brand, presence: true
    validates :html_body, presence: true
  end
end
