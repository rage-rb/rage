# frozen_string_literal: true

require "time"

begin
  require "base64"
rescue LoadError
  fail <<~ERR

    Rage depends on `base64` to encode cookies. Ensure the following line is added to your Gemfile:
    gem "base64"

  ERR
end

if !defined?(DomainName)
  fail <<~ERR

    Rage depends on `domain_name` to specify the domain name for cookies. Ensure the following line is added to your Gemfile:
    gem "domain_name"

  ERR
end

##
# Cookies provide a convenient way to store small amounts of data on the client side that persists across requests.
# They are commonly used for session management, personalization, and tracking user preferences.
#
# Rage cookies support simple, signed, and encrypted cookies.
#
# To use cookies, add the `domain_name` gem to your `Gemfile`:
#
# ```bash
# bundle add domain_name
# ```
#
# Additionally, if you need to use signed or encrypted cookies, see {Session} for setup steps.
#
# ## Usage
#
# ### Basic Cookies
#
# Read and write simple string values:
#
# ```ruby
# # Set a cookie
# cookies[:user_name] = "Alice"
#
# # Read a cookie
# cookies[:user_name] # => "Alice"
#
# # Delete a cookie
# cookies.delete(:user_name)
# ```
#
# ### Cookie Options
#
# Set cookies with additional options for security and control:
#
# ```ruby
# cookies[:user_id] = {
#   value: "12345",
#   path: "/users",
#   expires: 1.year.from_now,
#   secure: true,
#   httponly: true,
#   same_site: :lax
# }
# ```
#
# ### Encrypted Cookies
#
# Store sensitive data securely with automatic encryption:
#
# ```ruby
# # Set an encrypted cookie
# cookies.encrypted[:api_token] = "secret-token"
#
# # Read an encrypted cookie
# cookies.encrypted[:api_token] # => "secret-token"
#
# ```
#
# ### Signed Cookies
#
# Store readable values with tamper protection:
#
# ```ruby
# # Set a signed cookie
# cookies.signed[:user_id] = 123
#
# # Read a signed cookie
# cookies.signed[:user_id] # => "123"
# ```
#
# ### Permanent Cookies
#
# Create cookies that expire 20 years from now:
#
# ```ruby
# cookies.permanent[:remember_token] = "token-value"
#
# # Can be combined with encrypted
# cookies.permanent.encrypted[:user_id] = current_user.id
# ```
#
# ### Domain Configuration
#
# Control which domains can access your cookies:
#
# ```ruby
# # Specific domain
# cookies[:cross_domain] = { value: "data", domain: "example.com" }
#
# # All subdomains
# cookies[:shared] = { value: "data", domain: :all }
#
# # Multiple allowed domains
# cookies[:limited] = { value: "data", domain: ["app.example.com", "api.example.com"] }
# ```
#
# @see Session
#
class Rage::Cookies
  # @private
  def initialize(env, headers)
    @env = env
    @headers = headers
    @request_cookies = {}
    @parsed = false

    @jar = SimpleJar
  end

  # Read a cookie.
  #
  # @param key [Symbol]
  # @return [String]
  def [](key)
    value = request_cookies[key]
    @jar.load(value) if value
  end

  # Get the number of cookies.
  #
  # @return [Integer]
  def size
    request_cookies.count { |_, v| !v.nil? }
  end

  # Delete a cookie.
  #
  # @param key [Symbol]
  # @param path [String]
  # @param domain [String]
  def delete(key, path: "/", domain: nil)
    @request_cookies[key] = nil
    Rack::Utils.delete_cookie_header!(@headers, key, { path: path, domain: domain })
  end

  # Returns a jar that'll automatically encrypt cookie values before sending them to the client and will decrypt them
  # for read. If the cookie was tampered with by the user (or a 3rd party), `nil` will be returned.
  #
  # This jar requires that you set a suitable secret for the verification on your app's `secret_key_base`.
  #
  # @example
  #   cookies.encrypted[:user_id] = current_user.id
  def encrypted
    dup.tap { |c| c.jar = EncryptedJar }
  end

  # Returns a jar that'll automatically sign cookie values before sending them to the client and verify them
  # for read. If the cookie was tampered with by the user (or a 3rd party), `nil` will be returned.
  #
  # This jar requires that you set a suitable secret for the verification on your app's `secret_key_base`.
  #
  # @example
  #   cookies.signed[:user_id] = current_user.id
  def signed
    dup.tap { |c| c.jar = SignedJar }
  end

  # Returns a jar that'll automatically set the assigned cookies to have an expiration date 20 years from now.
  #
  # @example
  #   cookies.permanent[:user_id] = current_user.id
  def permanent
    dup.tap { |c| c.expires = Date.today.next_year(20) }
  end

  # Set a cookie.
  #
  # @param key [Symbol]
  # @param value [String, Hash]
  # @option value [String] :path ("/")
  # @option value [Boolean] :secure
  # @option value [Boolean] :httponly
  # @option value [nil, :none, :lax, :strict] :same_site
  # @option value [Time] :expires
  # @option value [String, Array<String>, :all] :domain
  # @option value [String] :value
  # @example
  #   cookie[:user_id] = current_user.id
  # @example
  #   cookie[:user_id] = { value: current_user.id, httponly: true, secure: true }
  def []=(key, value)
    unless value.is_a?(Hash)
      serialized_value = @jar.dump(value)
      @request_cookies[key] = serialized_value
      Rack::Utils.set_cookie_header!(@headers, key, { value: serialized_value, expires: @expires, path: "/" })
      return
    end

    if (domain = value[:domain])
      host = Rack::Request.new(@env).host

      processed_domain = if domain.is_a?(String)
        domain
      elsif domain == :all
        DomainName(host).domain
      elsif domain.is_a?(Array)
        domain.find { |candidate| candidate.casecmp?(host) } if host
      end
    end

    serialized_value = @jar.dump(value[:value])
    Rack::Utils.set_cookie_header!(@headers, key, {
      **value,
      path: value[:path] || "/",
      value: serialized_value,
      domain: processed_domain,
      expires: value[:expires] || @expires
    })
    @request_cookies[key] = serialized_value
  end

  def inspect
    cookies = request_cookies.transform_values do |v|
      decoded = Base64.urlsafe_decode64(v) rescue nil
      is_encrypted = decoded&.start_with?(EncryptedJar::PADDING)

      is_encrypted ? "<encrypted>" : v
    end

    "#<#{self.class.name} @request_cookies=#{cookies.inspect}"
  end

  # Parse an HTTP Cookie request header into a hash.
  # When a cookie name appears more than once, the first value is used.
  #
  # @param http_cookie [String, nil] the value of the `HTTP_COOKIE` Rack environment entry
  # @return [Hash<Symbol, String>] the parsed cookie names and unescaped values
  def self.parse_cookie_header(http_cookie)
    parsed_cookies = {}
    return parsed_cookies unless http_cookie

    http_cookie.split(/; */n).each do |cookie|
      next if cookie.empty?
      key, value = cookie.split("=", 2).yield_self { |k, _| [k.to_sym, _] }
      unless parsed_cookies.has_key?(key)
        parsed_cookies[key] = (Rack::Utils.unescape(value, Encoding::UTF_8) rescue value)
      end
    end

    parsed_cookies
  end

  private

  def request_cookies
    return @request_cookies if @parsed

    @parsed = true

    cookies = Rage.config.cookie_reader.call(@env) if Rage.config.cookie_reader
    cookies ||= self.class.parse_cookie_header(@env["HTTP_COOKIE"])

    @request_cookies.replace(cookies.merge(@request_cookies))
  end

  protected

  attr_writer :jar, :expires

  ####################
  #
  # Cookie Jars
  #
  ####################

  class SimpleJar
    def self.load(_)
      _
    end

    def self.dump(value)
      value.to_s
    end
  end

  module RbNaClKeyBuilder
    RBNACL_MIN_VERSION = Gem::Version.create("3.3.0")
    RBNACL_MAX_VERSION = Gem::Version.create("8.0.0")

    private

    def ensure_rbnacl!
      return if defined?(RbNaCl) &&
                Gem::Version.create(RbNaCl::VERSION) >= RBNACL_MIN_VERSION &&
                Gem::Version.create(RbNaCl::VERSION) < RBNACL_MAX_VERSION

      fail <<~ERR

        Rage depends on `rbnacl` [>= #{RBNACL_MIN_VERSION}, < #{RBNACL_MAX_VERSION}] to support encrypted and signed cookies. Ensure the following line is added to your Gemfile:
        gem "rbnacl"

      ERR
    end

    def build_key(secret, purpose:)
      if !secret
        raise "Rage.config.secret_key_base should be set to use encrypted or signed cookies"
      end

      RbNaCl::Hash.blake2b("", key: [secret].pack("H*"), digest_size: 32, personal: purpose)
    end
  end

  class EncryptedJar
    PURPOSE = "encrypted cookie"
    PADDING = "00"

    class << self
      include RbNaClKeyBuilder

      def load(value)
        box = primary_box

        begin
          box.decrypt(Base64.urlsafe_decode64(value).byteslice(2..))
        rescue ArgumentError
          Rage.logger.debug("Failed to decode encrypted cookie")
          nil
        rescue RbNaCl::CryptoError
          Rage.logger.debug("Failed to decrypt encrypted cookie")
          i ||= 0
          if (box = fallback_boxes[i])
            Rage.logger.debug { "Trying to decrypt with fallback key ##{i + 1}" }
            i += 1
            retry
          end
        end
      end

      def dump(value)
        # add two bytes to hold meta information, e.g. in case we
        # need to change the encryption algorithm in the future
        Base64.urlsafe_encode64(PADDING + primary_box.encrypt(value.to_s))
      end

      private

      def primary_box
        @primary_box ||= begin
          ensure_rbnacl!
          RbNaCl::SimpleBox.from_secret_key(build_key(Rage.config.secret_key_base, purpose: PURPOSE))
        end
      end

      def fallback_boxes
        @fallback_boxes ||= begin
          fallbacks = Rage.config.fallback_secret_key_base.map do |key|
            RbNaCl::SimpleBox.from_secret_key(build_key(key, purpose: PURPOSE))
          end

          fallbacks << RbNaCl::SimpleBox.from_secret_key(
            RbNaCl::Hash.blake2b(Rage.config.secret_key_base, digest_size: 32, salt: PURPOSE)
          )
        end
      end
    end # class << self
  end

  class SignedJar
    PURPOSE = "signed cookie"
    SEPARATOR = "."
    VERSION = "00"

    class << self
      include RbNaClKeyBuilder

      def load(value)
        version, encoded_value, digest = parse_signed_cookie(value)
        return nil if digest.nil?

        return nil unless version == VERSION

        signed_payload = signed_payload_for(version, encoded_value)
        return Base64.urlsafe_decode64(encoded_value) if verify_digest?(signed_payload, digest)

        Rage.logger.debug("Failed to verify signed cookie")
        nil
      rescue ArgumentError
        Rage.logger.debug("Failed to decode signed cookie")
        nil
      end

      def dump(value)
        encoded_value = Base64.urlsafe_encode64(value.to_s)
        signed_payload = signed_payload_for(VERSION, encoded_value)
        "#{signed_payload}#{SEPARATOR}#{digest_for(signed_payload, primary_signer)}"
      end

      private

      def parse_signed_cookie(value)
        parts = value.to_s.split(SEPARATOR, 3)
        return [nil, nil, nil] unless parts.length == 3

        version, encoded_value, digest = parts
        return [nil, nil, nil] if version.empty? || digest.empty?

        [version, encoded_value, digest]
      end

      def signed_payload_for(version, encoded_value)
        "#{version}#{SEPARATOR}#{encoded_value}"
      end

      def primary_signer
        @primary_signer ||= begin
          ensure_rbnacl!
          RbNaCl::HMAC::SHA512256.new(build_key(Rage.config.secret_key_base, purpose: PURPOSE))
        end
      end

      def fallback_signers
        @fallback_signers ||= Rage.config.fallback_secret_key_base.map do |key|
          RbNaCl::HMAC::SHA512256.new(build_key(key, purpose: PURPOSE))
        end
      end

      def digest_for(value, signer)
        Base64.urlsafe_encode64(signer.auth(value))
      end

      def verify_digest?(signed_payload, digest)
        decoded_digest = Base64.urlsafe_decode64(digest)
        signer = primary_signer
        i = 0
        while true
          begin
            if signer.verify(decoded_digest, signed_payload)
              return true
            end
          rescue RbNaCl::BadAuthenticatorError, RbNaCl::CryptoError
            # digest does not match this signer; continue to fallback keys
          end

          signer = fallback_signers[i]
          break if signer.nil?

          Rage.logger.debug { "Trying to verify signed cookie with fallback key ##{i + 1}" }
          i += 1
        end

        false
      rescue ArgumentError
        false
      end
    end # class << self
  end
end
