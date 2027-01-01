# encoding: UTF-8
# frozen_string_literal: true

# Note: Do not require "../object" here - this file is loaded from object.rb
# and adding that require would create a circular dependency.

require "securerandom"

module Parse
  class Error
    # 200	Error code indicating that the username is missing or empty.
    class UsernameMissingError < Error; end

    # 201	Error code indicating that the password is missing or empty.
    class PasswordMissingError < Error; end

    # Error code 202: indicating that the username has already been taken.
    class UsernameTakenError < Error; end

    # 203	Error code indicating that the email has already been taken.
    class EmailTakenError < Error; end

    # 204	Error code indicating that the email is missing, but must be specified.
    class EmailMissing < Error; end

    # 205	Error code indicating that a user with the specified email was not found.
    class EmailNotFound < Error; end

    # 125	Error code indicating that the email address was invalid.
    class InvalidEmailAddress < Error; end

    # Error code 205 (Parse::Response::ERROR_EMAIL_NOT_FOUND) raised by
    # {Parse::User.login!} and {Parse::User#verify_password} when Parse Server
    # returns code 205 because `preventLoginWithUnverifiedEmail` is enabled and
    # the account's email address has not been verified.
    #
    # It is a SUBCLASS of {AuthenticationError} on purpose: before this typed
    # error existed, the unverified-email rejection raised a plain
    # `AuthenticationError`, so existing callers wrapping {Parse::User.login!}
    # in `rescue AuthenticationError` must keep catching it (subclassing keeps
    # that contract — making it a sibling would be a silent breaking change).
    # Callers who want to special-case the unverified-email path just rescue
    # this narrower subclass FIRST.
    #
    # @example
    #   begin
    #     Parse::User.login!(username, password)
    #   rescue Parse::Error::EmailNotVerifiedError
    #     # Prompt user to check their inbox and verify their email
    #   rescue Parse::Error::AuthenticationError
    #     # Wrong credentials or other login failure (still catches the above
    #     # too, if no narrower rescue precedes it)
    #   end
    class EmailNotVerifiedError < AuthenticationError; end

    # Raised by {Parse::Client} when the SDK's client-side login rate-limit
    # guard fires — i.e. the same username has failed
    # {Parse::API::Users::LOGIN_MAX_FAILURES} or more times and the exponential
    # back-off window has not yet elapsed.
    #
    # The class is a subclass of {AuthenticationError} so that a single
    # <tt>rescue Parse::Error::AuthenticationError</tt> handler covers both
    # wrong-credential failures and lockout situations. Callers that need to
    # distinguish the lockout case just rescue this narrower subclass first.
    # Because the previous implementation raised a plain `RuntimeError`, there
    # is no prior `AuthenticationError` rescue contract to preserve — this is
    # a new typed entry in the login-failure taxonomy.
    #
    # Note that `Parse::Error < StandardError`, so a bare `rescue` or
    # `rescue StandardError` still catches this error.
    #
    # @example
    #   begin
    #     Parse::User.login!(username, password)
    #   rescue Parse::Error::AccountLockoutError => e
    #     # Too many failed attempts — tell the user how long to wait
    #     retry_in = e.message[/\d+/]
    #     render_lockout_page(retry_in: retry_in)
    #   rescue Parse::Error::AuthenticationError
    #     # Wrong credentials (or other login failure — also catches lockout
    #     # if no narrower rescue precedes it)
    #   end
    class AccountLockoutError < AuthenticationError; end
  end

  # The main class representing the _User table in Parse. A user can either be signed up or anonymous.
  # All users need to have a username and a password, with email being optional but globally unique if set.
  # You may add additional properties by redeclaring the class to match your specific schema.
  #
  # The default schema for the {User} class is as follows:
  #
  #   class Parse::User < Parse::Object
  #      # See Parse::Object for inherited properties...
  #
  #      property :auth_data, :object
  #      property :username
  #      property :password
  #      property :email
  #
  #      has_many :active_sessions, as: :session
  #   end
  #
  # *Signup*
  #
  # You can signup new users in two ways. You can either use a class method
  # {Parse::User.signup} to create a new user with the minimum fields of username,
  # password and email, or create a {Parse::User} object can call the {#signup!}
  # method. If signup fails, it will raise the corresponding exception.
  #
  #  user = Parse::User.signup(username, password, email)
  #
  #  #or
  #  user = Parse::User.new username: "user", password: "s3cret"
  #  user.signup!
  #
  # *Login/Logout*
  #
  # With the {Parse::User} class, you can also perform login and logout
  # functionality. The class special accessors for {#session_token} and {#session}
  # to manage its authentication state. This will allow you to authenticate
  # users as well as perform Parse queries as a specific user using their session
  # token. To login a user, use the {Parse::User.login} method by supplying the
  # corresponding username and password, or if you already have a user record,
  # use {#login!} with the proper password.
  #
  #  user = Parse::User.login(username,password)
  #  user.session_token # session token from a Parse::Session
  #  user.session # Parse::Session tied to the token
  #
  #  # You can login user records
  #  user = Parse::User.first
  #  user.session_token # nil
  #
  #  passwd = 'p_n7!-e8' # corresponding password
  #  user.login!(passwd) # true
  #
  #  user.session_token # 'r:pnktnjyb996sj4p156gjtp4im'
  #
  #  # logout to delete the session
  #  user.logout
  #
  # If you happen to already have a valid session token, you can use it to
  # retrieve the corresponding Parse::User.
  #
  #  # finds user with session token
  #  user = Parse::User.session(session_token)
  #
  #  user.logout # deletes the corresponding session
  #
  # *OAuth-Login*
  #
  # You can signup users using third-party services like Facebook and Twitter as
  # described in {http://docs.parseplatform.org/rest/guide/#signing-up
  # Signing Up and Logging In}. To do this with Parse-Stack, you can call the
  # {Parse::User.autologin_service} method by passing the service name and the
  # corresponding authentication hash data. For a listing of supported third-party
  # authentication services, see {http://docs.parseplatform.org/parse-server/guide/#oauth-and-3rd-party-authentication OAuth}.
  #
  #  fb_auth = {}
  #  fb_auth[:id] = "123456789"
  #  fb_auth[:access_token] = "SaMpLeAAiZBLR995wxBvSGNoTrEaL"
  #  fb_auth[:expiration_date] = "2025-02-21T23:49:36.353Z"
  #
  #  # signup or login a user with this auth data.
  #  user = Parse::User.autologin_service(:facebook, fb_auth)
  #
  # You may also combine both approaches of signing up a new user with a
  # third-party service and set additional custom fields. For this, use the
  # method {Parse::User.create}.
  #
  #  # or to signup a user with additional data, but linked to Facebook
  #  data = {
  #    username: "johnsmith",
  #    name: "John",
  #    email: "user@example.com",
  #    authData: { facebook: fb_auth }
  #  }
  #  user = Parse::User.create data
  #
  # *Linking/Unlinking*
  #
  # You can link or unlink user accounts with third-party services like
  # Facebook and Twitter as described in:
  # {http://docs.parseplatform.org/rest/guide/#linking-users Linking and Unlinking Users}.
  # To do this, you must first get the corresponding authentication data for the
  # specific service, and then apply it to the user using the linking and
  # unlinking methods. Each method returns true or false if the action was
  # successful. For a listing of supported third-party authentication services,
  # see {http://docs.parseplatform.org/parse-server/guide/#oauth-and-3rd-party-authentication OAuth}.
  #
  #  user = Parse::User.first
  #
  #  fb_auth = { ... } # Facebook auth data
  #
  #  # Link this user's Facebook account with Parse
  #  user.link_auth_data! :facebook, fb_auth
  #
  #  # Unlinks this user's Facebook account from Parse
  #  user.unlink_auth_data! :facebook
  #
  # @see Parse::Object
  class User < Parse::Object
    parse_class Parse::Model::CLASS_USER

    # ActiveModel naming relative to the `Parse` namespace, so Rails forms,
    # params, routes, and i18n see `Parse::User` as `user`
    # (`params[:user]`, `users_path`) rather than `parse_user`. `name` stays
    # "Parse::User". A subclass outside the `Parse` namespace keeps the
    # default naming.
    # @return [ActiveModel::Name]
    def self.model_name
      return super if name.nil? || !name.start_with?("Parse::")
      @_relative_model_name ||= ActiveModel::Name.new(self, Parse)
    end

    # When true (default), saving a new {Parse::User} that has a `password`
    # value routes through Parse Server's signup endpoint (`POST /parse/users`)
    # with the `X-Parse-Revocable-Session` header set, so the signup response
    # returns a session token that is applied to the in-memory user object
    # via the standard `sessionToken_set_attribute!` hydration path. Without
    # this flag, `Parse::User.new(...).save!` left `session_token` `nil`
    # because the underlying create path did not request a revocable session.
    #
    # Set to `false` to always create users without requesting a revocable
    # session token - for example, when a master-key server-side script is
    # provisioning user rows that will receive credentials later. New users
    # created with no password always fall through to the standard create
    # path regardless of this flag.
    #
    # `auth_data` (federated identity / OAuth) signup is deliberately NOT
    # triggered by this flag. `POST /parse/users` treats `auth_data` as a
    # claim against an existing account, so allowing mass-assigned `auth_data`
    # to trigger a revocable-session signup would let attacker-controlled
    # params plant another user's session token onto the in-memory object.
    # Use {.autologin_service} or {.signup} (the explicit class methods) for
    # OAuth-driven signup; both bypass the mass-assignment filter because the
    # caller is explicitly choosing the federated-identity flow.
    #
    # Inherited through subclasses via {ActiveSupport::Concern}'s
    # `class_attribute`, so an application-specific subclass may override
    # the default without affecting `Parse::User` itself.
    #
    # @return [Boolean]
    class_attribute :signup_on_save, instance_writer: false
    self.signup_on_save = true

    # @return [String] The session token if this user is logged in.
    attr_reader :session_token

    # @!attribute auth_data
    # The auth data for this Parse::User. Depending on how this user is authenticated or
    # logged in, the contents may be different, especially if you are using another third-party
    # authentication mechanism like Facebook/Twitter.
    # @return [Hash] Auth data hash object.
    property :auth_data, :object

    # @!attribute email
    # Emails are optional in Parse, but if set, they must be unique.
    # @return [String] The email field.
    property :email

    # @overload password=(value)
    # You may set a password for this user when you are creating them. Parse never returns a
    # Parse::User's password when a record is fetched. Therefore, normally this getter is nil.
    # While this API exists, it is recommended you use either the #login! or #signup! methods.
    # (see #login!)
    # @return [String] The password you set.
    property :password

    # @!attribute username
    # All Parse users have a username and must be globally unique.
    # @return [String] The user's username.
    property :username

    # @!attribute email_verified
    # Whether this user's email address has been verified. Set by Parse Server
    # when the user follows the verification link delivered by the email
    # adapter, and applied to the in-memory object by {#signup!} / signup-on-save
    # when the server includes it in the signup response (see
    # `SIGNUP_RESPONSE_APPLY_KEYS`).
    # @return [Boolean]
    property :email_verified, :boolean

    # @!attribute active_sessions
    # A has_many relationship to all {Parse::Session} instances for this user. This
    # will query the _Session collection for all sessions which have this user in it's `user`
    # column.
    # @version 1.7.1
    # @return [Array<Parse::Session>] A list of active Parse::Session objects.
    has_many :active_sessions, as: :session

    # @!attribute installations
    # A `has_many` query-form association resolving to all
    # {Parse::Installation} records whose `user` pointer is this user.
    # Useful for targeted push — e.g. sending a notification to every
    # device the user is signed into. This is a query (no column is
    # stored on `_User`); each access issues a `find` against
    # `_Installation` for `where(user: self)`.
    #
    # **Requires a master-key client.** Parse Server hardcodes
    # `_Installation` `find` to master-key-only at the REST layer, so
    # this association will return an empty array (or fail-closed
    # depending on agent scope) under a session-token-only / sessionless
    # client. The `user` pointer is also not a reliable owner identity
    # — devices outlive sessions and can change users — see
    # {Parse::Installation} for the full caveat list.
    # @return [Array<Parse::Installation>]
    has_many :installations, as: :installation

    # CHANGE -- ACLs can be managed
    # before_save do
    #   # You cannot specify user ACLs.
    #   self.clear_attribute_change!([:acl])
    # end

    # `emailVerified` is server-controlled: Parse Server flips it when the
    # user follows the verification link, and only master-key callers (e.g.
    # a `beforeSignUp` cloud function approving an internal email domain)
    # are meant to set it explicitly. Client writes from any platform —
    # this Ruby SDK, iOS, JS, etc. — are silently reverted at the
    # `_User.beforeSave` webhook boundary.
    #
    # This complements the SDK-side {SERVER_CONTROLLED_KEYS} strip
    # ({strip_server_controlled_keys!}), which removes the field from
    # outbound signup/create bodies before the request leaves the SDK.
    # The guard is the cross-client backstop and only runs when the
    # deployment has the Parse Server webhook callback wired to a Ruby app
    # running the `Parse::Webhooks` middleware. Reads are unaffected — a
    # logged-in user can still see their own `email_verified` flag.
    guard :email_verified, :master_only

    # @!visibility private
    # Thread-local key used by {.with_authdata_trust} to mark the
    # current hydration as a legitimate self-fetch (login/signup/MFA/
    # `/users/me`). Outside that scope, {#apply_attributes!} strips
    # `authData` from incoming server JSON so a `_User` query/find that
    # crosses ACL boundaries cannot leak another user's federated-identity
    # tokens into the in-memory object.
    AUTHDATA_TRUST_KEY = :__parse_stack_user_authdata_trusted

    class << self
      # @!visibility private
      # Run `block` in a scope where the next {Parse::User#apply_attributes!}
      # call is permitted to hydrate `authData` from the response. Used by
      # `login`/`login!`/`session!`/`create`/`link_auth_data!`/MFA paths
      # where the row being hydrated is provably the authenticating user.
      def with_authdata_trust
        prior = Thread.current[AUTHDATA_TRUST_KEY]
        Thread.current[AUTHDATA_TRUST_KEY] = true
        begin
          yield
        ensure
          Thread.current[AUTHDATA_TRUST_KEY] = prior
        end
      end

      # @!visibility private
      # True iff the calling thread is currently inside a
      # {.with_authdata_trust} scope.
      def authdata_trusted?
        Thread.current[AUTHDATA_TRUST_KEY] == true
      end

      # =========================================================================
      # Field-visibility DSL for _User
      # =========================================================================
      #
      # `_User` has two field-visibility flavors that vanilla
      # {Parse::Object.protect_fields} can't express on its own because
      # Parse Server's `protectedFieldsOwnerExempt` option special-cases
      # the owning user (the user sees their own row in full unless the
      # option is disabled). These helpers wrap that pattern.
      #
      # ## Prerequisites
      #
      # 1. Set `protectedFieldsOwnerExempt: false` in your Parse Server
      #    startup options. With the historical default `true`, the owning
      #    user is silently exempted from every `protectedFields` rule on
      #    `_User`, so {.master_only_fields} would still be visible to the
      #    user themselves. Parse Server's default for this option is
      #    changing to `false` in a future version; until your server
      #    adopts that default you must set it explicitly.
      # 2. For {.self_visible_fields}: add a self-pointer field on `_User`
      #    that points to the same user, and maintain it from a
      #    `beforeSave('_User')` Cloud Code trigger:
      #
      #    ```js
      #    Parse.Cloud.beforeSave(Parse.User, (req) => {
      #      const u = req.object;
      #      if (!u.get('self')) u.set('self', u);  // self-pointer
      #    });
      #    ```
      #
      # The SDK cannot install either of those — they're server-side
      # configuration — but the helpers below will warn if they detect
      # they're being mis-applied.

      # Hide one or more fields from query/get responses for **all**
      # non-master callers, including the owning user themselves.
      # Useful for admin-only metadata living on `_User`
      # (e.g. internal scoring, moderation notes).
      #
      # Requires Parse Server option `protectedFieldsOwnerExempt: false`.
      # With the default `true`, the owning user still sees these fields
      # on their own row.
      #
      # @param fields [Array<Symbol,String>] field names. Use snake_case
      #   Ruby property names; they're auto-converted to camelCase.
      # @return [Array<Symbol>] full master-only field list after this call.
      # @example
      #   class Parse::User
      #     property :my_opinion_of_them, :string
      #     master_only_fields :my_opinion_of_them
      #   end
      def master_only_fields(*fields)
        @master_only_fields ||= []
        @master_only_fields = (@master_only_fields + fields.flatten.map(&:to_sym)).uniq
        _warn_about_owner_exempt_prereq!
        _rebuild_user_protected_fields!
        @master_only_fields.dup
      end

      # Hide one or more fields from public/role/other-user callers, but
      # allow the **owning user** to see them. Useful for private profile
      # data that belongs to the user (e.g. preferences, private notes).
      #
      # Requires:
      # * Parse Server option `protectedFieldsOwnerExempt: false`.
      # * A self-pointer field on `_User` (named via `via:`, default
      #   `:self`) that is set to the row's own pointer by a
      #   `beforeSave('_User')` Cloud Code trigger.
      #
      # @param fields [Array<Symbol,String>] field names. snake_case OK.
      # @param via [Symbol,String] name of the self-pointer field on
      #   `_User` (default `:self`).
      # @return [Array<Symbol>]
      # @example
      #   class Parse::User
      #     property :favorite_color, :string
      #     self_visible_fields :favorite_color, via: :self
      #   end
      def self_visible_fields(*fields, via: :self)
        @self_visible_fields ||= []
        @self_visible_fields = (@self_visible_fields + fields.flatten.map(&:to_sym)).uniq
        @self_pointer_field = via.to_sym
        _warn_about_owner_exempt_prereq!
        _warn_about_self_pointer_prereq!(via)
        _rebuild_user_protected_fields!
        @self_visible_fields.dup
      end

      # Override {Parse::Object.protect_fields} on `_User` so that ad-hoc
      # uses (i.e. not through {.master_only_fields} /
      # {.self_visible_fields}) emit a one-time advisory pointing at the
      # higher-level helpers and the `protectedFieldsOwnerExempt` flag.
      # The behavior is otherwise unchanged.
      def protect_fields(pattern, fields)
        _warn_about_user_protect_fields! unless @_user_field_dsl_active
        super
      end

      # @!visibility private
      def _rebuild_user_protected_fields!
        @master_only_fields ||= []
        @self_visible_fields ||= []
        pointer = @self_pointer_field || :self
        all_hidden = (@master_only_fields + @self_visible_fields).uniq

        @_user_field_dsl_active = true
        begin
          protect_fields("*", all_hidden) unless all_hidden.empty?
          unless @self_visible_fields.empty?
            protect_fields("userField:#{pointer}", @master_only_fields)
          end
        ensure
          @_user_field_dsl_active = false
        end
      end

      # @!visibility private
      def _warn_about_user_protect_fields!
        return if @_user_protect_fields_warned
        @_user_protect_fields_warned = true
        _emit_user_field_advisory(
          "[Parse::User] protect_fields was called directly on _User. " \
          "For master-only and owner-visible field patterns prefer " \
          "`Parse::User.master_only_fields` and `Parse::User.self_visible_fields`. " \
          "Either way, ensure Parse Server is started with " \
          "`protectedFieldsOwnerExempt: false` (the historical default `true` — " \
          "changing to `false` in a future Parse Server version — exempts the " \
          "owning user from every protectedFields rule on _User, which silently " \
          "negates these protections for the user's own row).",
        )
      end

      # @!visibility private
      # Fires once when `master_only_fields` / `self_visible_fields` is first
      # used. Without `protectedFieldsOwnerExempt: false` in Parse Server's
      # startup options, neither helper does what its name promises -- the
      # default `true` silently exempts the owning user from every
      # protectedFields rule on _User. The SDK can't introspect Parse
      # Server's startup options, so we surface this as a one-time advisory
      # at declaration time so it's loud enough to catch before deploy.
      def _warn_about_owner_exempt_prereq!
        return if @_owner_exempt_warned
        @_owner_exempt_warned = true
        _emit_user_field_advisory(
          "[Parse::User] master_only_fields / self_visible_fields require " \
          "Parse Server option `protectedFieldsOwnerExempt: false`. With the " \
          "historical default `true`, the owning user is silently exempted " \
          "from every protectedFields rule on _User, so a field declared " \
          "master-only would still be visible to the user themselves on their " \
          "own row. Parse Server's default for this option is changing to " \
          "`false` in a future version (which makes these helpers work " \
          "without extra config), but until your server adopts that default " \
          "you must set `protectedFieldsOwnerExempt: false` in your " \
          "ParseServer options BEFORE deploying. See docs/acl_clp_guide.md §4.2.",
        )
      end

      # @!visibility private
      # Fires once when `self_visible_fields` is first used. The Parse
      # Server side requires (a) a self-pointer field on _User populated
      # by a beforeSave('_User') trigger, AND (b) a one-shot backfill on
      # any pre-existing user rows so the pointer is set before the
      # `userField:<via>` group matches them.
      def _warn_about_self_pointer_prereq!(via)
        return if @_self_pointer_warned
        @_self_pointer_warned = true
        _emit_user_field_advisory(
          "[Parse::User] self_visible_fields(via: :#{via}) requires a " \
          "self-pointer field named `#{via}` on _User pointing at the same " \
          "row, populated by a beforeSave('_User') Cloud Code trigger. " \
          "Existing user rows ALSO need a one-shot backfill (the trigger " \
          "only fires on save) -- without it, those rows never match the " \
          "`userField:#{via}` group and the field stays hidden from the " \
          "user themselves. See docs/acl_clp_guide.md §4.2.",
        )
      end

      # @!visibility private
      def _emit_user_field_advisory(msg)
        if Parse.respond_to?(:logger) && Parse.logger
          Parse.logger.warn(msg)
        else
          Kernel.warn(msg)
        end
      end
    end

    # @!visibility private
    # Defense-in-depth strip of `authData` on the way into the in-memory
    # User. Parse Server returns `authData` on `GET /users/:id` to any
    # caller with ACL read on the row, and the default `_User` ACL is
    # permissive in many deployments — without this filter, fetching a
    # different user (or iterating a `Parse::Query.new(User)` result set)
    # would expose their OAuth `access_token` / `id_token` to anyone who
    # JSON-renders the result (Rails views, agent tool output, logging).
    #
    # The strip runs unconditionally unless the caller is inside a
    # {.with_authdata_trust} scope, which is set by the self-fetch
    # paths in this file (login/login!/session!/create/link_auth_data!/
    # unlink_auth_data!) and by the MFA login extension. Trusted callers
    # pass through to `super` with the hash untouched. The PROTECTED
    # mass-assignment filter that runs inside `super` is unaffected.
    def apply_attributes!(hash, dirty_track: false, filter_protected: nil, protected_set: nil)
      if hash.is_a?(Hash) && !self.class.authdata_trusted?
        if hash.key?(:authData) || hash.key?("authData") ||
           hash.key?(:auth_data) || hash.key?("auth_data")
          hash = hash.dup
          raw_auth = hash[:authData] || hash["authData"] ||
                     hash[:auth_data] || hash["auth_data"]
          hash.delete(:authData)
          hash.delete("authData")
          hash.delete(:auth_data)
          hash.delete("auth_data")
          # Preserve ONLY a non-sensitive MFA status derived from the stripped
          # authData, so #mfa_enabled? / #mfa_status (and the #disable_mfa!
          # guard) work after an ordinary fetch without retaining the TOTP
          # secret, recovery codes, mobile number, or any OAuth provider token.
          # Non-MFA authData still strips to nil exactly as before.
          safe = sanitized_mfa_authdata(raw_auth)
          hash["authData"] = safe if safe
        end
      end
      super(hash, dirty_track: dirty_track, filter_protected: filter_protected, protected_set: protected_set)
    end

    # @!visibility private
    # Reduce a server-returned `authData` hash to a leak-safe MFA status.
    # Parse Server returns `authData.mfa` as +{ "secret" => ..., "recovery" =>
    # [...] }+ (the raw TOTP secret and one-time recovery codes) even on a
    # user's own session-token read, so the value itself must never be retained.
    # This keeps only `{ "mfa" => { "status" => "enabled" } }` when MFA is
    # configured, and returns `nil` otherwise (preserving the prior
    # strip-to-nil behavior for OAuth-only / non-MFA authData).
    # @return [Hash, nil]
    def sanitized_mfa_authdata(raw)
      return nil unless raw.is_a?(Hash)
      mfa = raw["mfa"] || raw[:mfa]
      return nil unless mfa.is_a?(Hash)

      status = mfa["status"] || mfa[:status]
      # An EXPLICIT non-"enabled" status is authoritative: treat the user
      # as disabled even if a stale `secret`/`recovery` lingers in the
      # blob. Without this, a residual credential would override an
      # explicit `status: "disabled"` and make `mfa_enabled?` report true
      # for a user who has turned MFA off.
      return nil if status.is_a?(String) && status != "enabled"

      recovery = mfa["recovery"] || mfa[:recovery]
      enabled = status == "enabled" ||
                (mfa["secret"] || mfa[:secret]).present? ||
                (recovery.is_a?(Array) ? recovery.any? : recovery.present?) ||
                (mfa["mobile"] || mfa[:mobile]).present?

      enabled ? { "mfa" => { "status" => "enabled" } } : nil
    end

    # @return [Boolean] true if this user is anonymous (i.e. created
    #   via the `authData.anonymous` provider rather than via signup
    #   with a username/password or a real OAuth provider).
    def anonymous?
      !anonymous_id.nil?
    end

    # Returns the anonymous identifier only if this user is anonymous.
    # @see #anonymous?
    # @return [String] The anonymous identifier for this anonymous user.
    def anonymous_id
      auth_data["anonymous"]["id"] if auth_data.present? && auth_data["anonymous"].is_a?(Hash)
    end

    # Adds the third-party authentication data to for a given service.
    # @param service_name [Symbol] The name of the service (ex. :facebook)
    # @param data [Hash] The body of the OAuth data. Dependent on each service.
    # @raise [Parse::Client::ResponseError] If user was not successfully linked
    def link_auth_data!(service_name, **data)
      response = client.set_service_auth_data(id, service_name, data)
      raise Parse::Client::ResponseError, response if response.error?
      self.class.with_authdata_trust { apply_attributes!(response.result) }
    end

    # Removes third-party authentication data for this user
    # @param service_name [Symbol] The name of the third-party service (ex. :facebook)
    # @raise [Parse::Client::ResponseError] If user was not successfully unlinked
    # @return [Boolean] True/false if successful.
    def unlink_auth_data!(service_name)
      response = client.set_service_auth_data(id, service_name, nil)
      raise Parse::Client::ResponseError, response if response.error?
      self.class.with_authdata_trust { apply_attributes!(response.result) }
    end

    # Upgrade an anonymous user (one created via the `authData.anonymous`
    # provider) into a full username/password account. This is the
    # SDK-side counterpart of the Parse JS SDK's
    # `_linkWith('username', ...)` flow — it sends a single
    # `PUT /users/:id` with the new credentials and an explicit
    # `authData: { anonymous: nil }` unlink in the same body, then
    # narrowly applies the server's response to the in-memory user.
    #
    # The `authData.anonymous` unlink is essential: leaving the anonymous
    # provider attached after assigning a username would let anyone else
    # who somehow learned the (random) anonymous id silently log in as
    # the freshly-named account, a documented Parse foot-gun.
    #
    # @param username [String] the username to claim. Must be unique.
    # @param password [String] the password to set on the account.
    # @param email [String, nil] optional email address. Must be unique
    #   if provided.
    # @raise [Parse::Error::AuthenticationError] when this instance has
    #   no attached `@session_token`, no objectId, or is not anonymous.
    # @raise [Parse::Error::UsernameMissingError] when `username` is blank.
    # @raise [Parse::Error::PasswordMissingError] when `password` is blank.
    # @raise [Parse::Error::UsernameTakenError] when Parse Server reports
    #   the username already exists.
    # @raise [Parse::Error::EmailTakenError] when Parse Server reports
    #   the email already exists.
    # @raise [Parse::Error::InvalidEmailAddress] when Parse Server
    #   reports the email is malformed.
    # @raise [Parse::Client::ResponseError] for any other error response.
    # @return [Boolean] true on success.
    def upgrade_anonymous!(username:, password:, email: nil)
      require_self_session!(:upgrade_anonymous!)
      if @id.nil? || @id.to_s.empty?
        raise Parse::Error::AuthenticationError,
              "Parse::User#upgrade_anonymous! requires a saved user (no objectId)"
      end
      unless anonymous?
        raise Parse::Error::AuthenticationError,
              "Parse::User#upgrade_anonymous! is only valid for anonymous users " \
              "(authData.anonymous is not present on this instance)"
      end
      if username.nil? || username.to_s.empty?
        raise Parse::Error::UsernameMissingError, "upgrade_anonymous! requires a username."
      end
      if password.nil? || password.to_s.empty?
        raise Parse::Error::PasswordMissingError, "upgrade_anonymous! requires a password."
      end

      body = {
        username: username.to_s,
        password: password.to_s,
        # Explicitly unlink the anonymous provider in the same request
        # that claims the new credentials — otherwise the account
        # remains takeover-able via the anonymous id.
        authData: { anonymous: nil },
      }
      body[:email] = email.to_s if email.is_a?(String) && !email.empty?

      response = client.update_user(@id, body, session_token: @session_token)

      if response.success?
        result = response.result || {}
        @updated_at = _server_date(result["updatedAt"]) || @updated_at
        # Parse Server may rotate the session token on a credential
        # change; apply it narrowly if present without going through the
        # full property writer chain.
        if result["sessionToken"].is_a?(String) && !result["sessionToken"].empty?
          @session_token = result["sessionToken"]
        end
        @auth_data.delete("anonymous") if @auth_data.is_a?(Hash)
        @username = username.to_s
        @email = email.to_s if email.is_a?(String) && !email.empty?
        @password = nil
        changes_applied!
        clear_partial_fetch_state!
        return true
      end

      case response.code
      when Parse::Response::ERROR_USERNAME_MISSING
        raise Parse::Error::UsernameMissingError, response
      when Parse::Response::ERROR_PASSWORD_MISSING
        raise Parse::Error::PasswordMissingError, response
      when Parse::Response::ERROR_USERNAME_TAKEN
        raise Parse::Error::UsernameTakenError, response
      when Parse::Response::ERROR_EMAIL_TAKEN
        raise Parse::Error::EmailTakenError, response
      when Parse::Response::ERROR_EMAIL_INVALID
        raise Parse::Error::InvalidEmailAddress, response
      end
      raise Parse::Client::ResponseError, response
    end

    # @!visibility private
    # So that apply_attributes! works with session_token for login
    def session_token_set_attribute!(token, track = false)
      @session_token = token.to_s
    end

    alias_method :sessionToken_set_attribute!, :session_token_set_attribute!

    # @return [Boolean] true if this user has a session token.
    def logged_in?
      self.session_token.present?
    end

    # Request a password reset for this user
    # @return [Boolean] true if it was successful requested. false otherwise.
    # @raise [Parse::Error::ServiceUnavailableError] if Parse Server returns a
    #   500/503 (e.g. no emailAdapter / publicServerURL configured). Callers that
    #   branch on the Boolean should rescue this; `if request_password_reset(email)`
    #   is not exception-safe on a misconfigured server.
    # @see Parse::User.request_password_reset
    def request_password_reset
      return false if email.nil?
      Parse::User.request_password_reset(email)
    end

    # Request that Parse Server (re)send this user's email-address verification
    # email. The server must have an email adapter and `verifyUserEmails` enabled.
    # @return [Boolean] true if the request was accepted, false otherwise.
    # @raise [Parse::Error::ServiceUnavailableError] if Parse Server returns a
    #   500/503 (e.g. no emailAdapter / `verifyUserEmails` disabled).
    # @see Parse::User.request_email_verification
    def request_email_verification
      return false if email.nil?
      Parse::User.request_email_verification(email)
    end

    # You may set a password for this user when you are creating them. Parse never returns a
    # @param passwd The user's password to be used for signing up.
    # @raise [Parse::Error::UsernameMissingError] If username is missing.
    # @raise [Parse::Error::PasswordMissingError] If password is missing.
    # @raise [Parse::Error::UsernameTakenError] If the username has already been taken.
    # @raise [Parse::Error::EmailTakenError] If the email has already been taken (or exists in the system).
    # @raise [Parse::Error::InvalidEmailAddress] If the email is invalid.
    # @raise [Parse::Client::ResponseError] An unknown error occurred.
    # @return [Boolean] True if signup it was successful. If it fails an exception is thrown.
    def signup!(passwd = nil)
      self.password = passwd || password
      if username.blank?
        raise Parse::Error::UsernameMissingError, "Signup requires a username."
      end

      if password.blank?
        raise Parse::Error::PasswordMissingError, "Signup requires a password."
      end

      signup_attrs = attribute_updates
      # See {#signup_create} for the rationale on the safe-pattern check.
      if self.class.signup_body_self_only_acl_safe?(signup_attrs)
        signup_attrs.except!(:createdAt, :updatedAt, "createdAt", "updatedAt")
      else
        signup_attrs.except!(*Parse::Properties::BASE_FIELD_MAP.flatten)
      end
      self.class.strip_server_controlled_keys!(signup_attrs)

      # first signup the user, then save any additional attributes
      response = client.create_user signup_attrs

      if response.success?
        # Restrict what the server can plant into the in-memory user via
        # the signup response, matching the defense in {#signup_create}.
        # `POST /parse/users` legitimately returns objectId, createdAt,
        # updatedAt (extracted into @-vars directly below), sessionToken,
        # and emailVerified. Any other key in the response body --
        # `authData`, `_rperm`, `_wperm`, `roles`, etc. -- is dropped, so
        # a compromised or MITM'd Parse Server cannot use this code path
        # to plant credentials/permissions onto the user we just signed
        # up. The previous `apply_attributes! response.result` accepted
        # every key the server returned through the typed property
        # writers (`authData_set_attribute!` exists because we declare
        # `property :auth_data, :object`), which was a footgun the
        # save-as-signup path had already addressed.
        result = response.result
        @id = result[Parse::Model::OBJECT_ID] || @id
        @created_at = _server_date(result["createdAt"]) || @created_at
        @updated_at = _server_date(result["updatedAt"] || result["createdAt"]) || @updated_at
        set_attributes!(result.slice(*SIGNUP_RESPONSE_APPLY_KEYS))
        # Drop the plaintext password from memory now that the server
        # has it hashed and we no longer need it. Matches the Parse JS
        # SDK behavior of clearing the password attribute after a
        # successful save/signup. Uses direct ivar assignment so the
        # dirty tracker doesn't record this clear as a pending change
        # that would be re-sent on the next save.
        @password = nil
        # Mirror Parse::Object#save: a successful round-trip means the
        # locally-set credential fields are now in sync with the server
        # and must NOT be re-sent on the next save. Without this, a
        # subsequent user.save! re-transmits `password`, which Parse
        # Server treats as a password change under
        # revokeSessionOnPasswordReset and revokes the session just
        # minted by this signup.
        changes_applied!
        clear_partial_fetch_state!
        return true
      end

      case response.code
      when Parse::Response::ERROR_USERNAME_MISSING
        raise Parse::Error::UsernameMissingError, response
      when Parse::Response::ERROR_PASSWORD_MISSING
        raise Parse::Error::PasswordMissingError, response
      when Parse::Response::ERROR_USERNAME_TAKEN
        raise Parse::Error::UsernameTakenError, response
      when Parse::Response::ERROR_EMAIL_TAKEN
        raise Parse::Error::EmailTakenError, response
      when Parse::Response::ERROR_EMAIL_INVALID
        raise Parse::Error::InvalidEmailAddress, response
      end
      raise Parse::Client::ResponseError, response
    end

    # Override of {Parse::Core::Actions::InstanceMethods#create} so that
    # saving a new user that has a `password` goes through Parse Server's
    # signup endpoint and the returned session token is applied to the
    # in-memory object. Falls through to the inherited raw `_User` insert
    # when the new user has no password or when {.signup_on_save} has been
    # disabled. Like the inherited `:create` path, the `before_create` /
    # `after_create` callback chain still fires and the method returns the
    # response's success flag (errors propagate to {Parse::Object#save} as
    # a `false` return, which the caller may turn into a
    # {Parse::RecordNotSaved} via `save!` / `autoraise: true`).
    #
    # `auth_data`-only signups (federated-identity / OAuth flows where no
    # password is set) are deliberately NOT routed through this path,
    # because `POST /parse/users` treats `auth_data` as an identity claim
    # against an existing user — accepting it from a mass-assigned hash
    # would expose a session-token planting vector. OAuth signup is the
    # responsibility of the explicit {#signup!} method (or
    # {Parse::User.autologin_service}), whose call sites necessarily make
    # the federated-identity decision themselves.
    # @!visibility private
    def create
      if self.class.signup_on_save && self.password.present?
        signup_create
      else
        super
      end
    end

    # Login and get a session token for this user.
    # @param passwd [String] The password for this user.
    # @return [Boolean] True/false if we received a valid session token.
    def login!(passwd = nil)
      self.password = passwd || self.password
      response = client.login(username.to_s, password.to_s)
      if response.success?
        # Unlike signup, login's response is the canonical state of an
        # existing user, including any linked authData. Applying the
        # full response body here is intentional -- the server is
        # telling us what the account currently looks like. (Compare
        # signup, where we narrow to an allow-list because a brand-new
        # account has no legitimate authData to report.)
        self.class.with_authdata_trust { apply_attributes! response.result }
        # Drop the plaintext password from memory now that the login
        # has succeeded. Direct ivar assignment so the dirty tracker
        # doesn't record this clear as a pending change.
        @password = nil
        # Clear dirty state so a subsequent user.save! does not re-send
        # `password` (which Parse Server would treat as a password
        # change and use to revoke the session this login just issued).
        # See the matching note in #signup!.
        changes_applied!
        clear_partial_fetch_state!
      end
      self.session_token.present?
    end

    # Replace each non-empty token in `text` with `[FILTERED]`. Used by the
    # `inspect` overrides on {Parse::User} and {Parse::Session} so a session
    # token does not land in logs, exception messages or console history.
    # @!visibility private
    # @param text [String] the inspect output.
    # @param tokens [Array<String, nil>] tokens to redact.
    # @return [String]
    def self.redact_session_token(text, *tokens)
      out = text.to_s
      tokens.each do |t|
        next unless t.is_a?(String) && !t.strip.empty?
        out = out.gsub(t, "[FILTERED]")
      end
      out
    end

    # Default inspect output with the session token redacted.
    # @return [String]
    def inspect
      self.class.redact_session_token(super, @session_token, @_session_token)
    end

    # Saves pending changes. When the save changes the password, Parse Server
    # revokes the user's other sessions, so this client's identity plane
    # drops every cached entry for the user to make the revocation visible
    # to mongo-direct reads at once.
    # @!visibility private
    def update!(raw: false, force: false)
      password_changing = changed.include?("password")
      result = super
      ok = raw ? (result.respond_to?(:success?) && result.success?) : result == true
      if ok && password_changing && client.respond_to?(:invalidate_user_identity)
        client.invalidate_user_identity(id)
      end
      result
    end

    # Deletes the user. Every cached identity entry for the user is dropped
    # from this client's identity plane, since Parse Server removes the
    # user's sessions with the account. The entries are dropped when the
    # delete returns, successful or not (a failure is usually "object not
    # found": the account is already gone or not visible to the caller, and
    # dropping cached entries is idempotent). A delete that raises leaves
    # them alone.
    # @param session [String] (see Parse::Object#destroy)
    # @return [Boolean] whether the operation was successful.
    def destroy(session: nil)
      user_id = id
      result = super
      begin
        client.invalidate_user_identity(user_id) if user_id.present? && client.respond_to?(:invalidate_user_identity)
      rescue StandardError
        # Never replace the delete's own outcome.
        nil
      end
      result
    end

    # Called by `Array#destroy` for each user in the batch with its
    # response. Drops the user's identity entries, as {#destroy} does, when
    # the delete succeeded or the row is already gone; a denied delete
    # leaves them alone.
    # @!visibility private
    def _after_batch_destroy(response = nil)
      applied = response.nil? ||
                (response.respond_to?(:success?) && response.success?) ||
                (response.respond_to?(:object_not_found?) && response.object_not_found?)
      return unless applied
      client.invalidate_user_identity(id) if id.present? && client.respond_to?(:invalidate_user_identity)
    end
    private :_after_batch_destroy

    # Invalid the current session token for this logged in user.
    # @return [Boolean] True/false if successful
    def logout
      return true if self.session_token.blank?
      client.logout session_token
      self.session_token = nil
      true
    rescue
      false
    end

    # @!visibility private
    def session_token=(token)
      @session = nil
      @session_token = token
    end

    # @return [Session] the session corresponding to the user's session token.
    def session
      if @session.blank? && @session_token.present?
        response = client.fetch_session(@session_token)
        # Trusted hydration: `response.result` is the server-side
        # _Session row, which legitimately includes `sessionToken`,
        # `createdAt`, `updatedAt`, and other protected keys. Route
        # through {Parse::Object.build} which handles the trusted-init
        # signalling.
        @session ||= Parse::Object.build(response.result, Parse::Model::CLASS_SESSION)
      end
      @session
    end

    # A non-master {Parse::Client} bound to this user's session token, for
    # acting on the server *as this user* with full ACL / CLP / `protectedFields`
    # enforcement and no master-key fallback. It mirrors the connection settings
    # of `base` (the configured client by default) but carries no master key and
    # binds {#session_token}, so even raw REST calls through it are authorized as
    # the user with no per-call ceremony. The web-counterpart of
    # {Parse::Webhooks::Payload#user_client}; the typical client-side entry point
    # is right after a login:
    #
    #   client = Parse::User.login(username, password).session_client
    #   Parse::Query.new("Post", client: client).results   # scoped to the user
    #
    # @param base [Parse::Client] the client whose connection settings to mirror.
    # @return [Parse::Client, nil] `nil` when the user has no session token
    #   (e.g. fetched/saved under the master key rather than logged in).
    def session_client(base = self.client)
      return nil if @session_token.nil? || @session_token.to_s.strip.empty?
      base.become(@session_token)
    end

    # @!visibility private
    # Keys that must never flow through `Parse::User.create` from a
    # mass-assigned hash. `authData` on the user-signup endpoint causes
    # Parse Server to silently log into the existing account that matches
    # that auth_data and return ITS sessionToken — full account takeover
    # if the caller blindly forwards client-supplied parameters.
    # `objectId` allows the caller to pick the user's identifier on
    # creation, sometimes targetable depending on Parse Server config.
    UNSAFE_CREATE_KEYS = %i[authData auth_data objectId id].freeze

    # @!visibility private
    # Fields that are server-controlled and must be stripped from any body
    # that the SDK sends to the signup endpoint or `Parse::User.create`,
    # regardless of who supplied them. Unlike {UNSAFE_CREATE_KEYS}, passing
    # one of these is not refused (no exception is raised); the field is
    # silently dropped before wire transit.
    #
    # `emailVerified` is the canonical case: Parse Server's default `_User`
    # CLP restricts writes to the master key, so a caller-supplied value
    # would normally be rejected anyway — but the SDK strips it as
    # defense-in-depth so signup with mass-assigned attributes cannot
    # smuggle a verified=true onto a brand-new account if the deployment
    # has loosened the default CLP. (Update-path coverage is handled by
    # the {Parse::Core::FieldGuards} declaration
    # {guard :email_verified, :master_only} below, which silently reverts
    # client writes at the `_User.beforeSave` webhook boundary.)
    #
    # The underscore-prefixed entries are internal Parse Server `_User`
    # bookkeeping columns (verify tokens, perishable tokens, the bcrypt
    # password hash, lockout state, etc.). Parse Server rejects writes to
    # them from non-master callers anyway, but the SDK strips them as a
    # belt-and-suspenders measure so a mass-assigned hash from request
    # parameters cannot reach the wire with these keys at all.
    #
    # The trusted signup-response apply path ({SIGNUP_RESPONSE_APPLY_KEYS})
    # is unaffected by this strip because it uses {#set_attributes!}, not
    # the dirty-tracked setter that {#attribute_updates} reads from.
    SERVER_CONTROLLED_KEYS = %i[
      emailVerified email_verified
      _hashed_password
      _email_verify_token _email_verify_token_expires_at
      _perishable_token _perishable_token_expires_at
      _password_history
      _failed_login_count
      _account_lockout_expires_at
    ].freeze

    # Creates a new Parse::User given a hash that maps to the fields defined in your Parse::User collection.
    #
    # Mass-assignment of `authData`/`auth_data`/`objectId` is refused. If you
    # intend to create-or-login a user via federated identity, use
    # {.autologin_service}. Passing
    # those keys directly bypasses the SDK's federated-identity wrapper
    # and risks returning a victim's sessionToken to whoever submitted
    # the request.
    #
    # @param body [Hash] The hash containing the Parse::User fields. The field `username` and `password` are required.
    # @option opts [Boolean] :use_master_key send the master key with the
    #   signup. Off by default: a master-key signup returns no session token
    #   and bypasses the `_User` create CLP. Pass `true` only for admin
    #   provisioning that needs that bypass.
    # @raise [ArgumentError] If `body` is not a Hash, or contains `authData`/`auth_data`/`objectId`. Use {.autologin_service} for federated flows.
    # @raise [Parse::Error::UsernameMissingError] If username is missing.
    # @raise [Parse::Error::PasswordMissingError] If password is missing.
    # @raise [Parse::Error::UsernameTakenError] If the username has already been taken.
    # @raise [Parse::Error::EmailTakenError] If the email has already been taken (or exists in the system).
    # @raise [Parse::Error::InvalidEmailAddress] If the email is invalid.
    # @raise [Parse::Client::ResponseError] An unknown error occurred.
    # @return [User] Returns a successfully created Parse::User.
    def self.create(body, **opts)
      assert_create_body_safe!(body)
      create_without_body_checks(body, **opts)
    end

    # @!visibility private
    # Signup without the {.assert_create_body_safe!} refusal. Reachable only
    # from inside the SDK ({.create} after validation, {.autologin_service}
    # after validating the caller's fields), so nothing in a caller-supplied
    # body can switch the refusal off.
    def self.create_without_body_checks(body, **opts)
      if body.is_a?(Hash)
        # Retired trust marker: never honored, and never sent to the server.
        body.delete(:__parse_stack_trusted_authdata)
        body.delete("__parse_stack_trusted_authdata")
      end
      strip_server_controlled_keys!(body)
      response = client.create_user(body, **opts)
      if response.success?
        body.delete :password # clear password before merging
        # Self-fetch trust: the response.result describes the user we
        # just created, so any returned authData IS that user's own
        # federated-identity payload — allow it through the hydration
        # strip in {#apply_attributes!}.
        return with_authdata_trust { Parse::User.build body.merge(response.result) }
      end

      case response.code
      when Parse::Response::ERROR_USERNAME_MISSING
        raise Parse::Error::UsernameMissingError, response
      when Parse::Response::ERROR_PASSWORD_MISSING
        raise Parse::Error::PasswordMissingError, response
      when Parse::Response::ERROR_USERNAME_TAKEN
        raise Parse::Error::UsernameTakenError, response
      when Parse::Response::ERROR_EMAIL_TAKEN
        raise Parse::Error::EmailTakenError, response
      end
      raise Parse::Client::ResponseError, response
    end
    private_class_method :create_without_body_checks

    # @!visibility private
    # Silently strips {SERVER_CONTROLLED_KEYS} from `body` in place. Used
    # by {.create}, {#signup!}, and {#signup_create} as defense-in-depth so
    # caller-supplied values for fields that Parse Server is meant to
    # control (currently just `emailVerified`) never reach the wire.
    # @return [Hash, Object] the same `body` object, mutated.
    def self.strip_server_controlled_keys!(body)
      return body unless body.is_a?(Hash)
      # Compared on the segment before the first dot, as in
      # {.assert_create_body_safe!}, so "emailVerified.x" is stripped too.
      body.delete_if do |k, _|
        SERVER_CONTROLLED_KEYS.include?(k.to_s.split(".", 2).first.to_s.to_sym)
      end
      body
    end

    # @!visibility private
    # Raises `ArgumentError` if `body` carries keys that would let an
    # attacker turn `Parse::User.create` into an account-takeover sink.
    # {.autologin_service} runs this on the caller's fields before adding
    # the `authData` it builds from its own arguments.
    def self.assert_create_body_safe!(body)
      unless body.is_a?(Hash)
        # A String or other non-Hash body can't be inspected key by key, and
        # a raw JSON string would reach the server unchecked.
        raise ArgumentError,
              "Parse::User.create expects a Hash of fields; got #{body.class}."
      end
      unsafe = body.each_key.select do |k|
        # Match on the segment before the first dot, so a dot-notation key
        # such as "authData.facebook" is refused like the bare key, and
        # refuse the `_auth_data_<provider>` storage columns.
        head = k.to_s.split(".", 2).first.to_s
        UNSAFE_CREATE_KEYS.include?(head.to_sym) || head.start_with?("_auth_data")
      end
      unless unsafe.empty?
        raise ArgumentError,
              "Refusing Parse::User.create with #{unsafe.inspect}. " \
              "These keys can be used for account takeover via federated-id " \
              "linking. Use Parse::User.autologin_service for federated " \
              "flows, or pass authData via that wrapper."
      end
    end

    # Automatically and implicitly signup a user if it did not already exists and
    # authenticates them (login) using third-party authentication data. May raise exceptions
    # similar to `create` depending on what you provide the _body_ parameter.
    # @param service_name [Symbol] the name of the service key (ex. :facebook)
    # @param auth_data [Hash] the specific service data to place in the user's auth-data for this service.
    # @param body [Hash] any additional User related fields or properties when signing up this User record.
    # @return [User] a logged in user, or nil.
    # @see User.create
    def self.autologin_service(service_name, auth_data, body: {})
      # The caller's fields get the same refusal as {.create}; only the
      # `authData` built here from the explicit arguments is exempt.
      assert_create_body_safe!(body)
      body = body.merge({ authData: { service_name => auth_data } })
      create_without_body_checks(body)
    end

    # Create and log in a new anonymous user via the
    # `authData.anonymous` provider. The returned user instance has a
    # `session_token` and an objectId, and {#anonymous?} returns true.
    # Later, after the user has chosen a username and password, upgrade
    # the account in-place with {#upgrade_anonymous!}.
    #
    # Parse Server requires the anonymous-provider payload to include a
    # client-generated `id`; this helper produces one via
    # `SecureRandom.uuid` so callers don't have to hand-roll the
    # `authData` shape.
    #
    # @return [User] a freshly-created, logged-in anonymous user.
    # @see #upgrade_anonymous!
    def self.anonymous_signup
      autologin_service(:anonymous, { id: SecureRandom.uuid })
    end

    # This method will signup a new user using the parameters below. The required fields
    # to create a user in Parse is the _username_ and _password_ fields. The _email_ field is optional.
    # Both _username_ and _email_ (if provided), must be unique. At a minimum, it is recommended you perform
    # a query using the supplied _username_ first to verify do not already have an account with that username.
    # This method will raise all the exceptions from the similar `create` method.
    # @see User.create
    def self.signup(username, password, email = nil, body: {})
      body = body.merge({ username: username, password: password })
      body[:email] = email if email.present?
      self.create(body)
    end

    # Login and return a Parse::User with this username/password combination.
    # @param username [String] the user's username
    # @param password [String] the user's password
    # @return [User] a logged in user for the provided username. Returns nil otherwise.
    # @raise [Parse::MFA::RequiredError] when the account has MFA enabled; use
    #   {.login_with_mfa} with the user's code.
    # @see .login!
    def self.login(username, password)
      response = client.login(username.to_s, password.to_s)
      return nil unless response.success?
      # Self-fetch trust: the login response IS the authenticating user;
      # any returned authData belongs to them.
      with_authdata_trust { Parse::User.build(response.result) }
    end

    # Login and return a Parse::User with this username/password combination,
    # raising on failure instead of returning nil. Mirrors the
    # `find_by_username!` / `find!` conventions: callers who treat an
    # unsuccessful login as an exceptional condition shouldn't have to
    # build their own `raise if .nil?` boilerplate around every call site.
    #
    # @param username [String] the user's username.
    # @param password [String] the user's password.
    # @return [User] the logged-in user.
    # @raise [Parse::Error::AuthenticationError] when Parse Server rejects
    #   the credentials, the request is rate-limited at the server, or the
    #   response is otherwise unsuccessful.
    # @see .login
    def self.login!(username, password)
      response = client.login(username.to_s, password.to_s)
      if response.success?
        # Self-fetch trust: see {.login}.
        with_authdata_trust { Parse::User.build(response.result) }
      else
        case response.code
        when Parse::Response::ERROR_EMAIL_NOT_FOUND
          # Parse Server throws code 205 (EMAIL_NOT_FOUND) when
          # `preventLoginWithUnverifiedEmail` is set and the account's email
          # address has not yet been verified. Raise the typed error so callers
          # can direct the user to verify their inbox without catching every
          # AuthenticationError.
          raise Parse::Error::EmailNotVerifiedError,
                "Parse::User.login! failed for #{username.inspect}: " \
                "email address is not verified (code=205)"
        else
          raise Parse::Error::AuthenticationError,
                "Parse::User.login! failed for #{username.inspect}: " \
                "#{response.error || "HTTP #{response.http_status}"} (code=#{response.code.inspect})"
        end
      end
    end

    # Request a password reset for a registered email.
    # @example
    #  user = Parse::User.first
    #
    #  # pass a user object
    #  Parse::User.request_password_reset user
    #  # or email
    #  Parse::User.request_password_reset("user@example.com")
    # @param email [String] The user's email address.
    # @return [Boolean] True/false if successful.
    # @raise [Parse::Error::ServiceUnavailableError] if Parse Server returns a
    #   500/503 (e.g. no emailAdapter / publicServerURL configured). Callers that
    #   branch on the Boolean should rescue this; `if request_password_reset(email)`
    #   is not exception-safe on a misconfigured server.
    def self.request_password_reset(email)
      email = email.email if email.is_a?(Parse::User)
      return false if email.blank?
      response = client.request_password_reset(email)
      response.success?
    end

    # Request that Parse Server (re)send the email-address verification email for
    # a registered, not-yet-verified user. The server must have an email adapter
    # and `verifyUserEmails` enabled.
    # @example
    #  # pass a user object
    #  Parse::User.request_email_verification(user)
    #  # or an email
    #  Parse::User.request_email_verification("user@example.com")
    # @param email [String] The user's email address (or a {Parse::User}).
    # @return [Boolean] True/false if the request was accepted.
    # @raise [Parse::Error::ServiceUnavailableError] if Parse Server returns a
    #   500/503 (e.g. no emailAdapter / `verifyUserEmails` disabled). Callers that
    #   branch on the Boolean should rescue this.
    def self.request_email_verification(email)
      email = email.email if email.is_a?(Parse::User)
      return false if email.blank?
      response = client.request_email_verification(email)
      response.success?
    end

    # Same as `session!` but returns nil if a user was not found or sesion token was invalid.
    # @return [User] the user matching this active token, otherwise nil.
    # @see #session!
    def self.session(token, opts = {})
      self.session! token, opts
    rescue Parse::Error::InvalidSessionTokenError
      nil
    end

    # Return a Parse::User for this active session token.
    # @raise [InvalidSessionTokenError] Invalid session token.
    # @raise [ArgumentError] when `opts` smuggles a conflicting
    #   `:session_token` key — the positional `token` argument is the
    #   only source of truth; rejecting the kwarg prevents a silent
    #   override that would authenticate as a different user.
    # @return [User] the user matching this active token
    # @see #session
    def self.session!(token, opts = {})
      if opts.is_a?(Hash) && (opts.key?(:session_token) || opts.key?("session_token"))
        raise ArgumentError,
              "Parse::User.session! takes the session token as its positional " \
              "argument; do not also pass it via opts[:session_token]"
      end
      # support Parse::Session objects
      token = token.session_token if token.respond_to?(:session_token)
      response = client.current_user(token, **opts)
      return nil unless response.success?
      # Self-fetch trust: `/users/me` returns the row owned by the
      # supplied session token, so authData here is that user's own.
      with_authdata_trust { Parse::User.build(response.result) }
    end

    # Block-scoped sugar around {Parse.with_session}: runs the block
    # with this user's `session_token` as the ambient session token for
    # the current fiber. Every Parse call inside the block that doesn't
    # explicitly pass `session_token:` or `use_master_key: true` will be
    # sent as this user.
    # @yield runs the block with the user's session in ambient scope.
    # @return [Object] the block's return value.
    # @raise [Parse::Error::AuthenticationError] when the user has no
    #   session token attached.
    # @example
    #   user = Parse::User.login!("alice", "pw")
    #   user.with_session do
    #     Post.all                # scoped to alice
    #     post.save               # scoped to alice
    #   end
    def with_session(&block)
      raise ArgumentError, "Parse::User#with_session requires a block" unless block_given?
      unless @session_token.is_a?(String) && !@session_token.empty?
        raise Parse::Error::AuthenticationError,
              "Parse::User#with_session requires an authenticated session — " \
              "obtain the instance via login/signup or call `user.session_token = '...'` first"
      end
      Parse.with_session(@session_token, &block)
    end

    # If the current session token for this instance is nil, this method finds
    # the most recent active Parse::Session token for this user and applies it to the instance.
    # The user instance will now be authenticated and logged in with the selected session token.
    # Useful if you need to call save or destroy methods on behalf of a logged in user.
    # @return [String] The session token or nil if no session was found for this user.
    def any_session!
      unless @session_token.present?
        _active_session = active_sessions(restricted: false, order: :updated_at.desc).first
        self.session_token = _active_session.session_token if _active_session.present?
      end
      @session_token
    end

    # =========================================================================
    # Session Management Methods
    # =========================================================================

    # Logout from all sessions, effectively signing out on all devices.
    # Optionally keep the current session active.
    #
    # **Self-guard.** Requires the user instance to carry a session token —
    # i.e. to have been obtained via login/signup or attached via
    # {#session_token=}. Without this, `user.id = victim_id;
    # user.logout_all!` could revoke another user's sessions if the
    # deployment has loose `_Session` write CLP. The guard fails closed
    # in the SDK so the deployment's CLP isn't the only line of defense.
    #
    # @param keep_current [Boolean] if true, keeps the current session active (default: false)
    # @return [Integer] the number of sessions revoked
    # @raise [Parse::Error::AuthenticationError] if the user has no session token
    # @example
    #   # Logout from all devices
    #   user.logout_all!
    #
    #   # Logout from all devices except current
    #   user.logout_all!(keep_current: true)
    def logout_all!(keep_current: false)
      return 0 unless id.present?
      require_self_session!("logout_all!")
      current_token = @session_token
      # Self-scope the _Session query: in client mode the ambient client
      # has no auth, so the query must carry this user's session token to
      # be authorized against /classes/_Session. Master-key mode ignores
      # the ambient since the master key still wins.
      count = Parse.with_session(current_token) do
        # Always revoke the OTHER sessions first under the live token —
        # destroying the calling session mid-loop invalidates the token
        # and the remaining deletes 401. Then, if not keeping current,
        # close the calling session via the dedicated logout endpoint.
        n = Parse::Session.revoke_all_for_user(self, except: current_token)
        unless keep_current
          begin
            Parse.client.logout(current_token)
            n += 1
          rescue Parse::Error::InvalidSessionTokenError
            # The calling session was already gone (server-side TTL or
            # concurrent revoke). Idempotent: count what we destroyed.
          end
        end
        n
      end
      # Every session but (optionally) the current one is gone server-side.
      # Drop the user's identity entries on this client and on the default
      # client (the logout above went through `Parse.client`). A kept
      # current token simply re-resolves on its next use.
      [client, Parse.client].uniq.each do |cl|
        cl.invalidate_user_identity(id) if cl.respond_to?(:invalidate_user_identity)
      end
      @session_token = nil unless keep_current
      @session = nil unless keep_current
      count
    end

    # Get the count of active (non-expired) sessions for this user.
    # Requires an authenticated session (see {#logout_all!} for the rationale).
    # @return [Integer] the number of active sessions
    # @raise [Parse::Error::AuthenticationError] if the user has no session token
    # @example
    #   count = user.active_session_count
    #   puts "User is logged in on #{count} devices"
    def active_session_count
      return 0 unless id.present?
      require_self_session!("active_session_count")
      Parse.with_session(@session_token) do
        Parse::Session.active_count_for_user(self)
      end
    end

    # Get all active sessions for this user.
    # Requires an authenticated session (see {#logout_all!} for the rationale).
    # @return [Array<Parse::Session>] array of active session objects
    # @raise [Parse::Error::AuthenticationError] if the user has no session token
    # @example
    #   user.sessions.each do |session|
    #     puts "Session created: #{session.created_at}"
    #   end
    def sessions
      return [] unless id.present?
      require_self_session!("sessions")
      Parse.with_session(@session_token) do
        Parse::Session.for_user(self).all
      end
    end

    # Check if this user has multiple active sessions (logged in on multiple devices).
    # @return [Boolean] true if user has more than one active session
    # @example
    #   if user.multi_session?
    #     puts "User is logged in on multiple devices"
    #   end
    def multi_session?
      active_session_count > 1
    end

    # Verify this user's password without minting a session token.
    #
    # Delegates to the `GET /parse/verifyPassword` endpoint (Parse Server
    # 7.1.0+) using this user's `username` and the supplied `password`. The
    # check is purely credential validation — no session is created on
    # success, and the user's existing sessions are unaffected.
    #
    # Use this as a step-up authentication gate: before allowing a sensitive
    # action (e.g. changing an email address or deleting an account), call
    # `verify_password` to confirm the caller still knows the password.
    #
    # @param password [String] the password to verify.
    # @return [Boolean] `true` if the credentials are valid.
    # @raise [Parse::Error::EmailNotVerifiedError] when the account exists but
    #   `preventLoginWithUnverifiedEmail` is enabled and the email has not been
    #   verified (Parse Server error code 205). The caller may want to prompt
    #   the user to check their inbox rather than treating this as a wrong-
    #   password failure.
    # @raise [Parse::Error::AuthenticationError] when the username does not
    #   exist or the password is wrong (code 101, `OBJECT_NOT_FOUND`).
    # @return [Boolean]
    # @example
    #   # Step-up check before a destructive action
    #   if user.verify_password(params[:current_password])
    #     user.destroy
    #   end
    def verify_password(password)
      response = client.verify_password(username.to_s, password.to_s)
      return true if response.success?

      case response.code
      when Parse::Response::ERROR_EMAIL_NOT_FOUND
        raise Parse::Error::EmailNotVerifiedError,
              "verify_password failed: email address is not verified (code=205)"
      else
        raise Parse::Error::AuthenticationError,
              "verify_password failed: " \
              "#{response.error || "HTTP #{response.http_status}"} (code=#{response.code.inspect})"
      end
    end

    # Inspect one effective object permission for this user. The richer
    # decision distinguishes a definite denial from missing local evidence.
    # This is a policy preflight; Parse Server remains authoritative.
    #
    # @param object [Parse::Object] the Parse object to check.
    # @param operation [Symbol] `:read`, `:write`, or `:delete`.
    # @param client [Parse::Client, nil] application whose CLP/roles to inspect.
    # @param authenticated [Boolean, nil] explicit authentication assertion.
    #   When omitted, an attached session token is required for user/role-
    #   specific grants; public grants can still be answered without one.
    # @param max_role_depth [Integer] inherited-role traversal limit.
    # @return [Parse::Access::Decision]
    def access_decision(object, operation, client: nil, authenticated: nil,
                                           max_role_depth: 10)
      require_relative "../../access" unless defined?(Parse::Access)
      Parse::Access.check(
        principal: self,
        object: object,
        operation: operation,
        client: client,
        authenticated: authenticated,
        max_role_depth: max_role_depth,
      )
    end

    # Inspect read, write, and delete while sharing one role-graph lookup.
    # @return [Hash<Symbol, Parse::Access::Decision>]
    def access_decisions(object, client: nil, authenticated: nil, max_role_depth: 10)
      require_relative "../../access" unless defined?(Parse::Access)
      Parse::Access.check_all(
        principal: self,
        object: object,
        client: client,
        authenticated: authenticated,
        max_role_depth: max_role_depth,
      )
    end

    # Return whether local evidence definitively grants read access. Unknown
    # states (partial objects, unresolved CLP/roles, or an id-only user) fail
    # closed.
    # @return [Boolean]
    def can_read?(object, **options)
      access_decision(object, :read, **options).allowed?
    end

    # Return whether local evidence definitively grants update access.
    # @return [Boolean]
    def can_write?(object, **options)
      access_decision(object, :write, **options).allowed?
    end

    # Return whether local evidence definitively grants delete access. Delete
    # uses the ACL write grant plus the class's delete CLP.
    # @return [Boolean]
    def can_delete?(object, **options)
      access_decision(object, :delete, **options).allowed?
    end

    # Return the transitive upward closure of role names this user
    # inherits permissions from.
    #
    # ## Authorization
    #
    # The role graph is privileged data: Parse Server's `_Role` class
    # ships with `acl_policy :private` precisely so anonymous clients
    # cannot enumerate role memberships. This method therefore routes
    # through the mongo-direct fast path under an EXPLICIT
    # authorization scope.
    #
    # By default, `as:` is set to `self` — the user instance itself,
    # meaning "I (this user) am asking about my own roles". The scope
    # is resolved via {Parse::ACLScope} and CLP is enforced against
    # `_Role`: the call succeeds iff the user's permission set
    # (`["*", user.id, "role:..."]`) is permitted to `find` on
    # `_Role`. Under Parse Server's default `_Role` CLP (master-only,
    # which {Parse::Role}'s `acl_policy :private` does not change),
    # the user's scope is NOT permitted, so this call raises
    # {Parse::CLPScope::Denied}. Apps that have explicitly opened
    # `_Role` CLP for authenticated users (e.g. `find:
    # { requiresAuthentication: true }`) will have the call succeed.
    #
    # Callers performing privileged work (computing ACL permission
    # sets, e.g. server-side filters) should pass `master: true` to
    # bypass the CLP check.
    #
    # **Breaking change:** Previously this method bypassed the
    # authorization check entirely (callers could construct a
    # `Parse::User` with any objectId via
    # `Parse::User.new.tap { |u| u.id = victim_id }` and enumerate
    # the victim's roles). The new contract is explicit-auth-required;
    # use `master: true` for the previous behavior.
    #
    # @param max_depth [Integer] maximum BFS depth (default: 10).
    # @param master [Boolean] when `true`, bypass `_Role` CLP and run
    #   the role-graph lookup under master mode. Use for ACL-building
    #   code paths inside the SDK or in admin tooling.
    # @param as [Parse::User, Parse::Pointer, nil] caller-scope. When
    #   `nil`, defaults to `self` (the user-asking-about-their-own-roles
    #   case). Pass a different user to ask "what would this caller
    #   see when introspecting this user's roles?"; the scope's
    #   permission set is checked against `_Role` CLP.
    # @return [Set<String>] role names (no `role:` prefix). Empty set
    #   when the user has no objectId yet or holds no roles.
    # @raise [Parse::CLPScope::Denied] when the scope cannot `find`
    #   on `_Role` under the current CLP.
    # @example
    #   # User reading their own roles (subject to _Role CLP):
    #   permission_set = (["*", user.id] + user.acl_roles.map { |n| "role:#{n}" }).uniq
    #   # Admin/SDK-internal code building ACL filters:
    #   permission_set = (["*", user.id] + user.acl_roles(master: true).map { |n| "role:#{n}" }).uniq
    def acl_roles(max_depth: 10, master: false, as: nil)
      return Set.new unless id.is_a?(String) && !id.empty?
      # Default `as:` to self so the common "user reading their own
      # roles" case works without ceremony when _Role CLP permits the
      # user. The CLP check + scope resolution happens inside
      # Parse::Role.all_for_user → Parse::MongoDB.role_names_for_user.
      effective_as = as.nil? && master != true ? self : as
      Parse::Role.all_for_user(
        self, max_depth: max_depth, master: master, as: effective_as,
      )
    end

    private

    # Self-guard for session-scoped instance methods. Fails closed when
    # the user instance carries no `@session_token`, preventing the
    # `Parse::User.new.tap { |u| u.id = victim_id }` attack on any
    # method that derives its authorization from the user's identity
    # alone. See {#logout_all!} for the full rationale.
    # @raise [Parse::Error::AuthenticationError] when no session token is attached.
    def require_self_session!(method_name)
      return if @session_token.is_a?(String) && !@session_token.empty?
      raise Parse::Error::AuthenticationError,
            "Parse::User##{method_name} requires an authenticated session — " \
            "obtain the instance via login/signup or call `user.session_token = '...'` first"
    end

    # Keys that {#signup_create} will accept from a `POST /parse/users`
    # response body and feed through {#set_attributes!}. `sessionToken`
    # is the operative output of the signup endpoint; `emailVerified` is
    # the only other field Parse Server commonly emits and is harmless to
    # apply. All other keys are dropped, even if the server response
    # contains them — this blocks a compromised or MITM'd Parse Server
    # from planting `authData`, `_rperm`, `_wperm`, `roles`, or other
    # security-sensitive fields into the in-memory user object via the
    # save-as-signup path. `objectId`, `createdAt`, and `updatedAt` are
    # extracted directly into the corresponding `@`-vars below and so do
    # not need to appear in this list.
    SIGNUP_RESPONSE_APPLY_KEYS = %w[sessionToken emailVerified].freeze

    # Strict matcher for a client-supplied `objectId` that the SDK could
    # plausibly have generated via Parse::Core::ParseReference. Used by
    # {.signup_body_self_only_acl_safe?} to gate the narrow whitelist of
    # client-supplied ACL+objectId pairs allowed through the signup body.
    PARSE_OBJECT_ID_FORMAT = /\A[A-Za-z0-9]{10}\z/.freeze

    # True when the signup-body `objectId` and `ACL` together describe the
    # safe self-only ownership pattern that {acl_policy} produces under
    # `owner: :self`: the body has a client-assigned `objectId` matching
    # the Parse-id format, and the ACL has exactly one entry granting
    # read+write to that same objectId. Any deviation — multiple keys, a
    # non-self key, a `*` (public) entry, a `role:` entry, missing or
    # extra permissions — fails the check and the strip-everything fallback
    # in {#signup_create} / {#signup!} runs as before.
    # @param body [Hash] signup request body, with symbol or string keys.
    # @return [Boolean]
    # @api private
    def self.signup_body_self_only_acl_safe?(body)
      return false unless body.is_a?(Hash)
      oid = body[:objectId] || body["objectId"]
      acl = body[:ACL] || body["ACL"]
      return false unless oid.is_a?(String) && oid.match?(PARSE_OBJECT_ID_FORMAT)
      return false unless acl.is_a?(Hash) && acl.size == 1
      perms = acl[oid] || acl[oid.to_s]
      return false unless perms.is_a?(Hash)
      normalized = perms.transform_keys(&:to_s)
      normalized == { "read" => true, "write" => true }
    end

    # Body of {#create} when signup-on-save applies. Mirrors the inherited
    # Parse::Object create path but uses `create_user` (signup endpoint)
    # instead of `create_object`, and so picks up the `sessionToken` that
    # Parse Server only emits on the signup endpoint. Errors are not
    # promoted to typed exceptions here (see {#signup!} for that variant);
    # the response's success flag is returned so the caller's `save` /
    # `save!` handles the failure via the standard `RecordNotSaved` path.
    def signup_create
      run_callbacks :create do
        body = attribute_updates
        # Strip server-managed and special fields from the request body.
        # createdAt/updatedAt are always stripped (purely server-managed).
        # objectId/ACL are normally stripped too (to prevent a caller
        # planting a permissive ACL or a colliding objectId), but the
        # narrow self-only ownership pattern produced by
        # `acl_policy ..., owner: :self` is allowed through so the user
        # can be created with self-R/W-only ACL in a single roundtrip.
        if self.class.signup_body_self_only_acl_safe?(body)
          body.except!(:createdAt, :updatedAt, "createdAt", "updatedAt")
        else
          body.except!(*Parse::Properties::BASE_FIELD_MAP.flatten)
        end
        self.class.strip_server_controlled_keys!(body)
        # Anonymous signup: do NOT forward the caller's session token to
        # POST /parse/users. The caller may be authenticated for an
        # unrelated reason (e.g., an admin app session running a signup
        # flow on behalf of someone else), but the user being created is
        # by definition someone new. Forwarding `_session_token` makes
        # Cloud Code `beforeSave(_User)` see `request.user = caller`,
        # which an integrator can mistake for "the new user". The signup
        # endpoint authenticates by the signup itself, not by a prior
        # session, so pass `nil` explicitly. The master key is not sent
        # either (see Parse::API::Users#create_user): Parse Server mints no
        # session token for a master-key signup.
        res = client.create_user(body, session_token: nil)
        unless res.error?
          result = res.result
          @id = result[Parse::Model::OBJECT_ID] || @id
          @created_at = _server_date(result["createdAt"]) || @created_at
          @updated_at = _server_date(result["updatedAt"] || result["createdAt"]) || @updated_at
          # Plaintext password is no longer needed locally; the server
          # has it hashed. Direct ivar assignment avoids re-dirtying the
          # field.
          @password = nil
          set_attributes!(result.slice(*SIGNUP_RESPONSE_APPLY_KEYS))
          # Promote the freshly-applied session token into `@_session_token`
          # so any in-flight after_create callback that calls back through
          # the SDK authenticates as the just-signed-up user. Without this,
          # the after_create `_assign_<field>!` callback installed by
          # `parse_reference` (and any other after_create hook that issues
          # an `update!`) reads `_session_token` (actions.rb:732) and finds
          # nil — `client.update_object(..., session_token: nil)` then
          # silently falls back to the master key under any configuration
          # that supplies one (client.rb:682-687 only attaches the session
          # token when `present?`; `DISABLE_MASTER_KEY` is not set on the
          # nil branch). The result was a user-scoped PUT silently
          # escalated to master-key authority, bypassing CLP and
          # `request.user` checks in `beforeSave` cloud code. Promoting
          # the new user's own session token here scopes the follow-up
          # update to the just-created user — the appropriate authority
          # for writes to their own row. The outer `save` zeroes
          # `@_session_token` again at actions.rb:830, so the promotion
          # is bounded by this in-flight save. The trust boundary here
          # is identical to the existing `SIGNUP_RESPONSE_APPLY_KEYS`
          # contract: the SDK already trusts `sessionToken` from a signup
          # response (it has to, to honor the signup contract); this fix
          # routes that same token to the in-flight auth context.
          @_session_token = @session_token if @session_token.present?
          # Clear dirty state BEFORE the `after_create` callback chain
          # fires. If a subclass declares `parse_reference` (default
          # field name with `precompute: false`), the after_create
          # `_assign_<field>!` callback issues an `update!` from inside
          # this `run_callbacks :create` block — and `attribute_updates`
          # would otherwise still carry `password` as dirty with a nil
          # current value, serializing as `password: { __op: "Delete" }`.
          # Parse Server's `_User` write path feeds that hash to
          # `@node-rs/bcrypt`, which raises
          # `Value is non of these types TypedArray<u8>, String`. Same
          # cleanup as `signup!`, just timed so the after_create
          # callbacks see a clean dirty set.
          changes_applied!
          clear_partial_fetch_state!
        end
        puts "Error creating #{self.parse_class}: #{res.error}" if res.error?
        res.success?
      end
    end
  end
end
