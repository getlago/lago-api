# frozen_string_literal: true

# A bearer token of the SCIM API, shown once as `lago_scim_<id>_<secret>`. Only the SHA256 digest of the secret is
# stored, and the token is never logged.
class ScimToken < ApplicationRecord
  include Discard::Model

  TOKEN_PREFIX = "lago_scim_"
  TOKEN_FORMAT = /\Alago_scim_(\h{8}-\h{4}-\h{4}-\h{4}-\h{12})_([A-Za-z0-9_-]{43})\z/

  self.discard_column = :deleted_at

  # The plaintext token, only on the instance that was just created.
  attr_reader :token

  belongs_to :organization

  default_scope -> { kept }

  validates :name, :token_digest, presence: true

  before_validation :generate_token, on: :create

  def self.digest(secret)
    OpenSSL::Digest::SHA256.hexdigest(secret)
  end

  # [token id, secret] of a well-formed token, without any query; nil for a malformed or missing one.
  def self.parse(token)
    TOKEN_FORMAT.match(token.to_s)&.captures
  end

  # A malformed token is refused before any query; a known id is checked in constant time against the digest.
  def self.authenticate(token)
    id, secret = parse(token)
    return unless id

    record = find_by(id:)
    record if record&.authentic?(secret)
  end

  # The secret matches the stored digest, compared in constant time, and the token has not expired.
  def authentic?(secret)
    ActiveSupport::SecurityUtils.secure_compare(token_digest, self.class.digest(secret.to_s)) && !expired?
  end

  def expired?(now = Time.current)
    expires_at.present? && expires_at <= now
  end

  private

  def generate_token
    self.id ||= SecureRandom.uuid
    secret = SecureRandom.urlsafe_base64(32)
    self.token_digest = self.class.digest(secret)
    @token = "#{TOKEN_PREFIX}#{id}_#{secret}"
  end
end

# == Schema Information
#
# Table name: scim_tokens
# Database name: primary
#
#  id              :uuid             not null, primary key
#  deleted_at      :datetime
#  expires_at      :datetime
#  last_used_at    :datetime
#  name            :string           not null
#  token_digest    :string           not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid             not null
#
# Indexes
#
#  index_scim_tokens_on_organization_id  (organization_id)
#  index_scim_tokens_on_token_digest     (token_digest) WHERE (deleted_at IS NULL)
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
