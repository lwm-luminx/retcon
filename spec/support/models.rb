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

class Member < ActiveRecord::Base
  include Retcon::Privacy::Model
  include Retcon::Model

  personal_data :email, kind: :contact
end

class Post < ActiveRecord::Base
  include Retcon::Privacy::Model
  include Retcon::Model

  belongs_to :member, optional: true
  belongs_to :reviewer, class_name: 'Member', optional: true

  versioned { scope(&:audience_id) }

  personal_data :body, kind: :content, shred: { owner: -> { ['Member', member_id] }, scope: :audience_id }
  data_subject :member, action: :delete, scope: :audience_id, shred_scope: ->(s) { "drafts:#{s}" }
  data_subject :reviewer, action: :nullify, scope: :audience_id
end

class PostAttachment < ActiveRecord::Base
  include Retcon::Privacy::Model

  belongs_to :post
  belongs_to :member

  after_destroy { self.class.purged_keys << storage_key }

  def self.purged_keys = @purged_keys ||= []

  data_subject :member, action: :destroy, scope: ->(s) { joins(:post).where(posts: { audience_id: s }) }
end

class MemberBan < ActiveRecord::Base
  include Retcon::Privacy::Model

  belongs_to :member
  belongs_to :created_by, class_name: 'Member', optional: true

  data_subject :member_id, subject: 'Member', action: :delete, scoped: :keep, scope: :audience_id,
                           note: 'Leaving an audience must not shed a ban'
  data_subject :created_by_id, subject: 'Member', action: :nullify, scoped: :keep, scope: :audience_id,
                               note: 'What they did as staff'
end

class Receipt < ActiveRecord::Base
  include Retcon::Privacy::Model

  belongs_to :member

  data_subject :member_id, subject: 'Member', action: :keep, note: 'Tax retention'
end
