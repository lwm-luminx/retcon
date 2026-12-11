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

      # The owner's key for a scope, made if it doesn't exist (create: false returns nil instead). owner: a record,
      # or [type, id]. scope: anything with to_s (an audience id), or nil for the owner's one general key.
      def key_for(owner, scope: nil, create: true)
        type, id = identify(owner)
        scope = scope&.to_s
        found = Key.find_by(owner_type: type, owner_id: id, scope:)
        return found if found || !create

        secret = wrap(SecureRandom.random_bytes(32))
        Key.insert_all([{ owner_type: type, owner_id: id, scope:, secret: }],
                       unique_by: :index_retcon_shred_keys_owner)
        Key.find_by!(owner_type: type, owner_id: id, scope:)
      end

      # Deletes an owner's keys: one scope, every scope (scope: :all, the default) or the general key (scope: nil).
      # Every value encrypted under them is unreadable from now on, wherever it was copied. Returns how many keys.
      def shred(owner, scope: :all)
        type, id = identify(owner)
        keys = Key.where(owner_type: type, owner_id: id)
        keys = keys.where(scope: scope&.to_s) unless scope == :all
        count = keys.delete_all
        Retcon.instrument(:shredded, owner_type: type, owner_id: id, scope:, keys: count) if count.positive?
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

      def unwrap(secret)
        return secret.delete_prefix('r1:').unpack1('m0') if secret.start_with?('r1:')
        raise Error, 'a wrapped shred key needs Retcon::Shred.key_encryption_key' unless key_encryption_key

        bytes = secret.delete_prefix('w1:').unpack1('m0')
        cipher = OpenSSL::Cipher.new(CIPHER).decrypt
        cipher.key = key_encryption_key
        cipher.iv = bytes[0, 12]
        cipher.auth_tag = bytes[12, 16]
        cipher.update(bytes[28..]) + cipher.final
      end

      def identify(owner)
        return [owner[0].to_s, owner[1].to_s] if owner.is_a?(Array)
        raise ArgumentError, 'a shred owner needs an id' if owner.id.nil?

        [owner.class.polymorphic_name, owner.id.to_s]
      end

      private

      def keyring = Context.state[:shred_keyring] || {}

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
