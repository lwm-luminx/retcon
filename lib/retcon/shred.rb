# frozen_string_literal: true

require 'openssl'

module Retcon
  # Crypto-shredding: values encrypted under a key that belongs to one owner (a person, a record), so deleting that
  # key makes every copy of the values unreadable at once, backups included. Keep the keys table out of backups
  # (Retcon::Privacy.pg_dump_exclusions does) and a restored backup holds only ciphertext nobody can read.
  #
  #   key = Retcon::Shred.key_for(user, scope: audience.id)     # made on first use
  #   blob = Retcon::Shred.encrypt('Sober', key, context: 'tribe_memberships.tag_ref')
  #   Retcon::Shred.decrypt(blob, context: 'tribe_memberships.tag_ref') # => "Sober"
  #   Retcon::Shred.shred(user, scope: audience.id)              # => 1; decrypt now returns nil
  #
  # Models declare shredded fields with Retcon::Privacy::Model (personal_data ..., shred: { owner: :user }).
  #
  # Values are AES-256-GCM with a random 96-bit IV, so the same value encrypted twice (for two people, or twice for
  # one) never gives the same ciphertext; the key id and the context (table.field) are bound in as associated data,
  # so a ciphertext can't be moved to another field. A value is JSON inside, so strings, numbers and ids round-trip.
  # Matching on shredded values means decrypting them: load the rows, Shred.preload their keys, compare in memory.
  module Shred
    PREFIX = 'rs1:'
    TABLE = 'retcon_shred_keys'
    CIPHER = 'aes-256-gcm'

    # A key: one per owner and scope. secret is the 32-byte key in base64 ("r1:"), or wrapped under
    # key_encryption_key ("w1:") when one is set. Deleting the row is the shred.
    class Key < ActiveRecord::Base
      self.table_name = TABLE

      def raw = Shred.unwrap(secret)
    end

    class << self
      # A 32-byte key that wraps every stored key, so the keys table alone (a leaked dump) can't decrypt anything.
      # Rails: Rails.application.key_generator.generate_key('retcon shred', 32). Optional; set it before the first
      # key is written, since keys written without it stay unwrapped.
      attr_reader :key_encryption_key

      def key_encryption_key=(key)
        raise ArgumentError, 'key_encryption_key must be 32 bytes' if key && key.bytesize != 32

        @key_encryption_key = key
      end

      # Key encryption keys used before the current one (after rotating the secret they come from): keys wrapped
      # under them still unwrap, and rewrap! moves them to the current one. Newest first.
      def previous_key_encryption_keys = @previous_key_encryption_keys || []

      def previous_key_encryption_keys=(keys)
        keys = Array(keys).compact
        raise ArgumentError, 'key encryption keys must be 32 bytes' unless keys.all? { |k| k.bytesize == 32 }

        @previous_key_encryption_keys = keys
      end

      # Wraps every stored key under the current key_encryption_key (after a rotation, or to wrap keys stored before
      # one was set), in batches. Returns how many keys it rewrote. Keys no known key encryption key opens are left as
      # they are and counted in `unreadable`: { rewrapped:, unreadable: }.
      def rewrap!(batch_size: 500)
        raise Error, 'rewrap! needs Retcon::Shred.key_encryption_key' unless key_encryption_key

        counts = { rewrapped: 0, unreadable: 0 }
        Key.find_each(batch_size:) do |key|
          next if current?(key.secret)

          raw = begin
            unwrap(key.secret)
          rescue Error, OpenSSL::Cipher::CipherError
            counts[:unreadable] += 1
            next
          end
          Key.where(id: key.id).update_all(secret: wrap(raw))
          counts[:rewrapped] += 1
        end
        counts
      end

      # Builds a composite scope string when a purpose prefix is given ("tribes:aud_1", or "tribes" when unscoped).
      def compose_scope(scope = nil, purpose: nil)
        return scope&.to_s if purpose.nil?

        scope.nil? ? purpose.to_s : "#{purpose}:#{scope}"
      end

      # The owner's key for a scope (and optional purpose), made if it doesn't exist (create: false returns nil
      # instead). owner: a record, or [type, id]. scope: anything with to_s (an audience id), or nil.
      def key_for(owner, scope: nil, purpose: nil, create: true)
        type, id = identify(owner)
        full_scope = compose_scope(scope, purpose:)
        found = Key.find_by(owner_type: type, owner_id: id, scope: full_scope)
        return found if found || !create

        secret = wrap(SecureRandom.random_bytes(32))
        Key.insert_all([{ owner_type: type, owner_id: id, scope: full_scope, secret: }],
                       unique_by: :index_retcon_shred_keys_owner)
        Key.find_by!(owner_type: type, owner_id: id, scope: full_scope)
      end

      # Deletes an owner's keys: one scope, one purpose across every scope (purpose: :tribes), one purpose in one scope
      # (scope: aud_id, purpose: :tribes), every key (scope: :all, the default) or the general key (scope: nil).
      def shred(owner, scope: :all, purpose: nil)
        type, id = identify(owner)
        keys = scoped_keys_relation(Key.where(owner_type: type, owner_id: id), scope:, purpose:)
        delete_keys(keys, owner_type: type, owner_id: id, scope:, purpose:)
      end

      # Shred keys for a filtered relation of owners in one DELETE, without loading records or collecting ids.
      # The subquery must run before deleting the owners. Key.owner_id stores even UUID and integer ids as text.
      def shred_owners(owners, scope: :all, purpose: nil)
        raise ArgumentError, 'expected an Active Record relation' unless owners.is_a?(ActiveRecord::Relation)

        model = owners.klass
        raise ArgumentError, 'owners need a single primary key' unless model.primary_key.is_a?(String)

        type = model.polymorphic_name
        id = model.arel_table[model.primary_key]
        ids = owners.reselect(Arel.sql('CAST(? AS text)', id))
        keys = scoped_keys_relation(Key.where(owner_type: type, owner_id: ids), scope:, purpose:)
        delete_keys(keys, owner_type: type, scope:, purpose:)
      end

      # Deletes the keys embedded in the given ciphertexts (rs1:...). Returns how many keys were deleted.
      def shred_blobs(blobs)
        return 0 unless Retcon.connection.data_source_exists?(TABLE)

        ids = Array(blobs).filter_map { |b| key_id(b) }.uniq
        return 0 if ids.empty?

        delete_keys(Key.where(id: ids), key_ids: ids)
      end

      # Shared by redaction and privacy scrubbing so every deletion invalidates preloaded keys before callbacks.
      def delete_keys(keys, **event)
        raise ArgumentError, 'expected shred keys' unless keys.is_a?(ActiveRecord::Relation) && keys.klass == Key

        count = keys.delete_all
        if count.positive?
          Context.state[:shred_keyring]&.clear
          Retcon.instrument(:shredded, **event, keys: count)
        end
        count
      end

      def encrypt(value, key, context:)
        return nil if value.nil?

        cipher = OpenSSL::Cipher.new(CIPHER).encrypt
        cipher.key = key.raw
        iv = cipher.random_iv
        cipher.auth_data = aad(key.id, context)
        body = cipher.update(JSON.generate([value])) + cipher.final
        PREFIX + [uuid_bytes(key.id) + iv + cipher.auth_tag + body].pack('m0')
      end

      # The value, or nil when its key has been shredded. A value without the prefix is plaintext written before the
      # field was shredded, and comes back as it is, so existing rows keep working until they are rewritten.
      def decrypt(blob, context:)
        return blob unless ciphertext?(blob)

        key_id, iv, tag, body = split(blob)
        raw = keyring.fetch(key_id) { keyring[key_id] = Key.find_by(id: key_id)&.raw }
        return nil if raw.nil?

        cipher = OpenSSL::Cipher.new(CIPHER).decrypt
        cipher.key = raw
        cipher.iv = iv
        cipher.auth_tag = tag
        cipher.auth_data = aad(key_id, context)
        JSON.parse(cipher.update(body) + cipher.final).first
      end

      def ciphertext?(value) = value.is_a?(String) && value.start_with?(PREFIX)

      # Whether a value's key is gone.
      def shredded?(blob) = ciphertext?(blob) && !Key.exists?(id: split(blob).first)

      # The key id a ciphertext was written under.
      def key_id(blob) = ciphertext?(blob) ? split(blob).first : nil

      # Loads the keys for many ciphertexts in one query, for the rest of the current Shred.cached block (decrypting a
      # table's worth of rows to match them in memory).
      def preload(blobs)
        ids = blobs.filter_map { |b| key_id(b) }.uniq - keyring.keys
        found = Key.where(id: ids).to_h { |k| [k.id, k.raw] }
        ids.each { |id| keyring[id] = found[id] }
      end

      # Caches keys for the block, so decrypting many values reads each key once. Outside a block every decrypt
      # reads its key, so a shred is seen at once.
      def cached
        before = Context.state[:shred_keyring]
        Context.state[:shred_keyring] = before || {}
        yield
      ensure
        Context.state[:shred_keyring] = before
      end

      def wrap(raw)
        return "r1:#{[raw].pack('m0')}" unless key_encryption_key

        cipher = OpenSSL::Cipher.new(CIPHER).encrypt
        cipher.key = key_encryption_key
        iv = cipher.random_iv
        body = cipher.update(raw) + cipher.final
        "w1:#{[iv + cipher.auth_tag + body].pack('m0')}"
      end

      # The raw key: tries the current key encryption key, then the previous ones.
      def unwrap(secret)
        return secret.delete_prefix('r1:').unpack1('m0') if secret.start_with?('r1:')

        keks = [key_encryption_key, *previous_key_encryption_keys].compact
        raise Error, 'a wrapped shred key needs Retcon::Shred.key_encryption_key' if keks.empty?

        keks.each_with_index do |kek, i|
          return unwrap_with(secret, kek)
        rescue OpenSSL::Cipher::CipherError
          raise if i == keks.size - 1
        end
      end

      def identify(owner)
        return [owner[0].to_s, owner[1].to_s] if owner.is_a?(Array)
        raise ArgumentError, 'a shred owner needs an id' if owner.id.nil?

        [owner.class.polymorphic_name, owner.id.to_s]
      end

      private

      def scoped_keys_relation(keys, scope:, purpose:)
        if purpose && scope == :all
          prefix = Key.sanitize_sql_like(purpose.to_s)
          keys.where(scope: purpose.to_s).or(keys.where('scope LIKE ?', "#{prefix}:%"))
        elsif purpose
          keys.where(scope: compose_scope(scope, purpose:))
        elsif scope == :all
          keys
        else
          keys.where(scope: scope&.to_s)
        end
      end

      def keyring = Context.state[:shred_keyring] || {}

      def current?(secret)
        return false unless secret.start_with?('w1:')

        unwrap_with(secret, key_encryption_key)
        true
      rescue OpenSSL::Cipher::CipherError
        false
      end

      def unwrap_with(secret, kek)
        bytes = secret.delete_prefix('w1:').unpack1('m0')
        cipher = OpenSSL::Cipher.new(CIPHER).decrypt
        cipher.key = kek
        cipher.iv = bytes[0, 12]
        cipher.auth_tag = bytes[12, 16]
        cipher.update(bytes[28..]) + cipher.final
      end

      def aad(key_id, context) = "#{key_id}|#{context}"

      def split(blob)
        bytes = blob.delete_prefix(PREFIX).unpack1('m0')
        [bytes_uuid(bytes[0, 16]), bytes[16, 12], bytes[28, 16], bytes[44..]]
      end

      def uuid_bytes(uuid) = [uuid.delete('-')].pack('H*')

      def bytes_uuid(bytes)
        hex = bytes.unpack1('H*')
        [hex[0, 8], hex[8, 4], hex[12, 4], hex[16, 4], hex[20, 12]].join('-')
      end
    end
  end
end
