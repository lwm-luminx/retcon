# frozen_string_literal: true

class Venue < ActiveRecord::Base
  include Retcon::Model

  has_many :events, dependent: :destroy
  validates :name, presence: true

  versioned do
    scope(&:audience)
  end
end

class Event < ActiveRecord::Base
  include Retcon::Model

  belongs_to :venue, optional: true
  validates :name, presence: true

  # A side effect that must not run when Retcon replays history.
  after_save { self.class.saves << id unless Retcon.replaying? }

  def self.saves = @saves ||= []
end

class Link < ActiveRecord::Base
  include Retcon::Edge

  retcon_triple subject: %i[subject_type subject_id], predicate: :predicate, object: %i[object_type object_id]
end

# Health notes, each encrypted under its own key, and versioned: history keeps only ciphertext.
class Note < ActiveRecord::Base
  include Retcon::Privacy::Model
  include Retcon::Model

  personal_data :body, :summary, kind: :health, shred: { owner: :itself }, note: 'Emptied when the case closes'
  personal_data :author, kind: :personal
end

# Tribe-style picks: one key per user and audience, matched by decrypting in memory, kept out of backups.
class Pick < ActiveRecord::Base
  include Retcon::Privacy::Model

  data_policy backup: false, note: 'Lost in a disaster restore'
  personal_data :tag_ref, kind: :health, shred: { owner: -> { ['User', user_id] }, scope: :audience_id }
end

class LoginEvent < ActiveRecord::Base
  include Retcon::Privacy::Model

  personal_data :ip_address, kind: :network, retain: 90.days
  personal_data :row, kind: :network, retain: 1.year, expire: :row
end
