# encoding: UTF-8
# frozen_string_literal: true

module Parse
  class Agent
    # The ConstraintTranslator converts JSON-style query constraints
    # (like those from LLM function calls) into Parse REST API format.
    #
    # It enforces strict security validation:
    # - Blocks dangerous operators that allow code execution ($where, $function, etc.)
    # - Rejects unknown operators (whitelist-based approach)
    # - Limits query depth to prevent DoS attacks
    #
    # @example Basic translation
    #   ConstraintTranslator.translate({
    #     "plays" => { "$gte" => 1000 },
    #     "artist" => "Beatles"
    #   })
    #   # => {"plays" => {"$gte" => 1000}, "artist" => "Beatles"}
    #
    # @example Blocked operator raises SecurityError
    #   ConstraintTranslator.translate({ "$where" => "this.a > 1" })
    #   # => raises ConstraintSecurityError
    #
    module ConstraintTranslator
      extend self

      # Security error for blocked operators that allow code execution
      class ConstraintSecurityError < SecurityError
        attr_reader :operator, :reason

        def initialize(message, operator: nil, reason: nil)
          @operator = operator
          @reason = reason
          super(message)
        end
      end

      # Validation error for unknown/invalid operators
      class InvalidOperatorError < StandardError
        attr_reader :operator

        def initialize(message, operator: nil)
          @operator = operator
          super(message)
        end
      end

      # Operators that are BLOCKED - they allow arbitrary code execution
      # These are blocked regardless of permission level
      BLOCKED_OPERATORS = %w[
        $where
        $function
        $accumulator
        $expr
      ].freeze

      # Whitelist of allowed Parse query operators
      ALLOWED_OPERATORS = %w[
        $lt $lte $gt $gte $ne $eq
        $in $nin $all $exists
        $regex $options
        $text $search
        $near $nearSphere $geoWithin $geoIntersects
        $centerSphere $box $polygon $geometry
        $maxDistance $maxDistanceInMiles
        $maxDistanceInKilometers $maxDistanceInRadians
        $relatedTo $inQuery $notInQuery
        $containedIn $containsAll
        $select $dontSelect
        $or $and $nor
      ].freeze

      # Operators whose value carries an inner sub-query of the shape
      # `{className:, where:, key:}`. Each must be validated through
      # {Tools.assert_class_accessible!} so the LLM cannot reach into a
      # hidden class via the sub-query, and the inner `where` must be
      # recursively re-translated so blocked operators inside it are
      # also caught.
      CROSS_CLASS_OPERATORS = %w[
        $inQuery $notInQuery $select $dontSelect
      ].freeze

      # Field-name keys (non-operator) that are never permitted in a
      # caller-supplied where: constraint, regardless of class or permission
      # level. These are internal Parse Server columns whose presence in a
      # $match filter creates a 1-bit-per-query oracle that can exfiltrate
      # bcrypt hashes, session tokens, or reset tokens character-by-character
      # via count deltas. The list covers:
      #
      # - Exact names (lowercased storage form and camelCase API form)
      # - A prefix that catches per-provider columns stored as
      #   `_auth_data_facebook`, `_auth_data_google`, etc.
      # - The REST names `sessionToken` and `authData`. Parse Server before
      #   9.12.0 lets a non-master query constrain or sort `_User` on these
      #   (GHSA-9v83-v857-2xf8), so a session-scoped agent on the REST path
      #   could recover tokens and auth IDs of the users it can read. A
      #   dot-notation key such as `authData.anonymous.id` is checked by its
      #   root, and the key is checked both as given and in its wire form,
      #   so `session_token` and `auth_data` are refused too.
      #
      # Overlaps Parse::PipelineSecurity::INTERNAL_FIELDS_DENYLIST, which
      # covers the aggregate pipeline path independently (the two modules
      # can be loaded in any order; duplication is intentional). The REST
      # names `sessionToken` and `authData` are specific to this list: they
      # are not stored under those names in MongoDB.
      DENIED_WHERE_KEYS = %w[
        _hashed_password _password_history
        _session_token _sessionToken
        _email_verify_token _perishable_token
        _failed_login_count _account_lockout_expires_at
        _rperm _wperm
        _auth_data
        sessionToken authData
      ].freeze

      # Prefix-based check (catches _auth_data_facebook, _auth_data_google, …).
      DENIED_WHERE_KEY_PREFIXES = %w[_auth_data_].freeze

      # Maximum query depth to prevent DoS via deeply nested structures
      MAX_QUERY_DEPTH = 8

      # NEW-TOOLS-7: cap $regex pattern length. Patterns larger than this
      # are rejected before reaching MongoDB. 256 is generous for the
      # legitimate analyst-facing patterns the agent surface is designed
      # for (prefix anchors, simple character classes) while keeping the
      # worst-case backtracking cost on any one pattern bounded.
      MAX_REGEX_PATTERN_LENGTH = 256

      # Allowed $options flag characters: the shared
      # {Parse::RegexSecurity::ALLOWED_OPTIONS} list (`imsu`). The extended
      # flag `x` is refused because it lets comments hide a quantifier from
      # the pattern check.
      ALLOWED_REGEX_OPTIONS = defined?(Parse::RegexSecurity::ALLOWED_OPTIONS) ? Parse::RegexSecurity::ALLOWED_OPTIONS : "imsu"

      # Older heuristic for nested-quantifier ReDoS patterns, kept for
      # callers that reference it. Patterns are now checked by
      # {Parse::RegexSecurity.validate!}, which parses the pattern. This
      # heuristic matches a quantifier (`+` or `*`) INSIDE a
      # parenthesized group that is itself followed by a quantifier
      # (`+`, `*`, or `?`) — the structural shape that drives
      # exponential time on adversarial inputs (`(a+)+`, `(a*)*`,
      # `(x|y)+?` are all reachable). Stricter than the audit's
      # suggested heuristic, which would false-positive on innocuous
      # patterns like `^foo.*bar.*$`. Anchored prefixes without
      # nested-quantifier-groups (`^bar(a+)+` is still refused; plain
      # `^foo.*` is not).
      REDOS_NESTED_QUANTIFIER_RE = /\([^)]*[+*][^)]*\)[+*?]/.freeze

      # Fiber-storage key holding the class whose field names are being
      # resolved; see {#translate}.
      CLASS_SCOPE_KEY = :parse_agent_constraint_class

      # Translate JSON constraints to Parse query format.
      # Validates all operators against the security whitelist.
      #
      # @param constraints [Hash] the query constraints from LLM
      # @raise [ConstraintSecurityError] if blocked operators are used
      # @raise [InvalidOperatorError] if unknown operators are used
      # @return [Hash] translated constraints for Parse REST API
      # @param constraints [Hash] the query constraints from LLM
      # @param agent [Parse::Agent, nil] optional agent context for per-agent
      #   class-filter enforcement on embedded cross-class operators
      #   (`$inQuery` / `$select`). Passed positionally (not keyword) so a
      #   bracket-less Hash literal at the call site — `translate("key" => val)`
      #   — continues to parse as a single positional Hash under Ruby 3+
      #   kwargs separation. Adding a kwarg would have turned the same call
      #   into "empty kwargs + missing positional arg."
      #
      # @param class_name [String, nil] the class the constraints apply to.
      #   When given, field keys are resolved the way the field-policy check
      #   resolves them ({Parse::Agent::MetadataRegistry.wire_field_names}):
      #   a declared `field:` name such as `PublicText` is kept exactly, so the
      #   column that was checked is the column that is queried. Embedded
      #   `$inQuery`/`$select` clauses resolve against their own className.
      def translate(constraints, agent = nil, class_name = nil)
        return {} if constraints.nil? || constraints.empty?
        previous = Fiber[CLASS_SCOPE_KEY]
        Fiber[CLASS_SCOPE_KEY] = class_name&.to_s
        begin
          translate_in_scope(constraints, agent)
        ensure
          Fiber[CLASS_SCOPE_KEY] = previous
        end
      end

      # Check if constraints are valid without raising.
      #
      # @param constraints [Hash] the query constraints
      # @return [Boolean] true if valid, false otherwise
      def valid?(constraints)
        translate(constraints)
        true
      rescue ConstraintSecurityError, InvalidOperatorError
        false
      end

      # Refuse a sort field that names an internal or credential column. A
      # sort on such a field reveals its value through row order, the same
      # oracle a where: constraint gives.
      # @param fields [Array<String>] field names from an `order:` value.
      # @raise [ConstraintSecurityError] for a denied field.
      def assert_order_fields_permitted!(fields)
        Array(fields).each { |f| assert_where_key_permitted!(f.to_s) }
        nil
      end

      private

      def translate_in_scope(constraints, agent)
        raise InvalidOperatorError.new(
          "Constraints must be a Hash, got #{constraints.class}",
          operator: nil,
        ) unless constraints.is_a?(Hash)

        constraints.transform_keys(&:to_s).each_with_object({}) do |(key, value), result|
          # Check for blocked operators at the root level
          if key.start_with?("$")
            validate_operator!(key, agent)
          end
          # H1 / M1: reject keys that reference internal Parse Server columns.
          # These enable bcrypt-hash and session-token oracle attacks via
          # count deltas even when operators are otherwise clean.
          assert_where_key_permitted!(key)
          result[columnize(key)] = if key == "$relatedTo"
              translate_related_to_value(value, depth: 0, agent: agent)
            else
              translate_value(value, depth: 0, agent: agent)
            end
        end
      end

      # Translate a single value, handling nested operators
      #
      # @param value [Object] the value to translate
      # @param depth [Integer] current nesting depth
      # @return [Object] the translated value
      def translate_value(value, depth:, agent: nil)
        raise InvalidOperatorError.new(
          "Query exceeds maximum depth of #{MAX_QUERY_DEPTH}",
          operator: nil,
        ) if depth > MAX_QUERY_DEPTH

        case value
        when Hash
          translate_hash_value(value, depth: depth, agent: agent)
        when Array
          value.map { |v| translate_value(v, depth: depth + 1, agent: agent) }
        else
          value
        end
      end

      # Translate a hash value (could be operators or a pointer/object)
      def translate_hash_value(hash, depth:, agent: nil)
        # Check if it's a Parse type (Pointer, Date, File, GeoPoint). A Parse
        # type value carries no operators, so a `__type` hash that also has a
        # `$` key is refused instead of being passed through unvalidated.
        if parse_type?(hash)
          op_key = hash.keys.find { |k| k.to_s.start_with?("$") }
          return hash if op_key.nil?
          raise ConstraintSecurityError.new(
            "SECURITY: a `__type` value cannot also carry the operator #{op_key}.",
            operator: op_key.to_s,
            reason: :operator_in_parse_type,
          )
        end

        # Classify each key INDEPENDENTLY rather than branching on whether
        # *every* key is an operator. A hash that mixes an operator key with a
        # non-operator (field) sibling — reachable as a `$or`/`$and`/`$nor`
        # array element — must still validate and dispatch the operator. The
        # previous all-or-nothing `keys.all?(operator)` gate routed any mixed
        # hash to the field branch, which skipped `validate_operator!` AND the
        # cross-class / `$relatedTo` accessibility checks: a blocked operator
        # (`$where`) or an off-allowlist cross-class / relation reference could
        # smuggle through alongside a throwaway field key. Per-key dispatch
        # closes that hole while preserving behavior for pure-operator and
        # pure-field hashes.
        hash.transform_keys(&:to_s).each_with_object({}) do |(k, v), result|
          if k.start_with?("$")
            result[k] = translate_operator_value(k, v, depth: depth, agent: agent)
          else
            # Field-name key: enforce the internal-field denylist at every
            # nesting level (so a key nested inside `$and`/`$or`/`$nor` cannot
            # bypass the top-level check), then columnize and recurse.
            assert_where_key_permitted!(k)
            result[columnize(k)] = translate_value(v, depth: depth + 1, agent: agent)
          end
        end
      end

      # Validate and translate a single operator (`$`-prefixed) key/value pair.
      # Centralized so the operator denylist/whitelist and the cross-class /
      # `$relatedTo` accessibility checks run for operators in pure-operator
      # hashes AND for operators mixed with field-key siblings.
      def translate_operator_value(op, val, depth:, agent: nil)
        validate_operator!(op, agent)
        # NEW-TOOLS-7: validate $regex / $options operands before
        # forwarding to MongoDB.
        assert_regex_operand_safe!(op, val) if op == "$regex" || op == "$options"
        if CROSS_CLASS_OPERATORS.include?(op)
          translate_cross_class_value(op, val, depth: depth + 1, agent: agent)
        elsif op == "$relatedTo"
          translate_related_to_value(val, depth: depth + 1, agent: agent)
        else
          translate_value(val, depth: depth + 1, agent: agent)
        end
      end

      # Translate the value of a cross-class operator
      # (`$inQuery`/`$notInQuery`/`$select`/`$dontSelect`). The value
      # carries an embedded `className` that must be validated against
      # the active accessibility policy, and an embedded `where` that
      # must be recursively translated so blocked operators (e.g.
      # `$where` nested inside) cannot smuggle through.
      def translate_cross_class_value(op, val, depth:, agent: nil)
        return val unless val.is_a?(Hash)
        val = val.transform_keys(&:to_s)
        embedded_class_name = nil
        embedded_where = nil

        if op == "$select" || op == "$dontSelect"
          # Shape: { "query" => { "className" => "X", "where" => {...} }, "key" => "field" }
          query_part = val["query"]
          if query_part.is_a?(Hash)
            query_part = query_part.transform_keys(&:to_s)
            embedded_class_name = query_part["className"]
            embedded_where = query_part["where"]
          end
        else
          # $inQuery / $notInQuery shape: { "className" => "X", "where" => {...} }
          embedded_class_name = val["className"]
          embedded_where = val["where"]
        end

        if embedded_class_name
          assert_embedded_class_accessible!(op, embedded_class_name, agent: agent)
        end

        # The `key` a `$select` / `$dontSelect` reads from the inner class is
        # a field reference too: `key: "sessionToken"` matches outer rows
        # against other users' tokens.
        if (op == "$select" || op == "$dontSelect") && val.key?("key")
          assert_where_key_permitted!(val["key"].to_s)
        end

        # Recursively translate the inner where clause so denied
        # operators inside it surface immediately.
        #
        # NOTE: `translate`'s second parameter is POSITIONAL (see the
        # signature comment at line 149-153 for the Ruby-3 kwargs
        # rationale). Passing `agent: agent` here would bundle the
        # agent into a Hash literal `{agent: <Parse::Agent>}` and pass
        # that Hash as the positional `agent` argument, so the inner
        # `assert_embedded_class_accessible!` would call
        # `Tools.assert_class_accessible!(class_name, agent: <Hash>)`
        # — the per-agent class-filter check then crashes on
        # `Hash#class_filter_permits?` and the `rescue StandardError`
        # wraps the NoMethodError as ConstraintSecurityError, silently
        # disabling the per-agent class filter on every nested
        # cross-class hop. Keep this call POSITIONAL.
        if embedded_where.is_a?(Hash)
          translated_where = translate(embedded_where, agent, embedded_class_name)
          new_val = val.dup
          if op == "$select" || op == "$dontSelect"
            query_part = new_val["query"].transform_keys(&:to_s)
            query_part["where"] = translated_where
            new_val["query"] = query_part
          else
            new_val["where"] = translated_where
          end
          val = new_val
        end

        # Then recursively walk the rest for depth/operator enforcement.
        translate_value(val, depth: depth, agent: agent)
      end

      # Validate the owning-object class named by a `$relatedTo` constraint.
      #
      # `$relatedTo` has the shape `{ object: <Pointer>, key: <relation field> }`.
      # Unlike `$inQuery` / `$select` it carries no `className` / inner `where`,
      # so it is NOT a {CROSS_CLASS_OPERATORS} entry — but it DOES reach across
      # to a second class: the owning object whose relation is being read. Left
      # unvalidated, an agent narrowed to one class (or with a class globally
      # `agent_hidden`) could still name a relation anchored on an off-allowlist
      # class via the `object` pointer. That is the SDK-surface analog of
      # GHSA-wmwx-jr2p-4j4r, where Parse Server's own `$relatedTo` bypassed the
      # owning object's ACL. Run the owning class through the same accessibility
      # policy as every other cross-class hop, then translate the value normally.
      #
      # Fails closed when the owning class cannot be resolved from `object`: an
      # unresolvable pointer is exactly the shape that would otherwise slip the
      # check, so refuse the constraint rather than skip it.
      def translate_related_to_value(val, depth:, agent: nil)
        owning_class = related_to_owning_class(val)
        if owning_class.nil? || owning_class.to_s.empty?
          raise ConstraintSecurityError.new(
            "SECURITY: $relatedTo requires a resolvable owning-object class; " \
            "none could be determined from its `object` pointer.",
            operator: "$relatedTo",
            reason: :cross_class_denied,
          )
        end
        # The owning object must be one concrete object. An operator or any
        # other non-String objectId (`{ "$exists" => true }`) makes Parse
        # Server below 9.10.5 match relations of every owning object, without
        # the owning object's ACL (GHSA-58m4-cqvw-4vgh).
        # A Hash holding both "object" and :object (or "key" and :key) would
        # let the checks read one entry while the other is sent.
        %w[object key].each do |slot|
          next unless val.is_a?(Hash) && val.key?(slot) && val.key?(slot.to_sym)
          raise ConstraintSecurityError.new(
            "SECURITY: $relatedTo names `#{slot}` twice (String and Symbol keys).",
            operator: "$relatedTo",
            reason: :duplicate_key,
          )
        end
        key = val["key"] || val[:key]
        unless key.is_a?(String) && RELATED_TO_KEY_RE.match?(key)
          raise ConstraintSecurityError.new(
            "SECURITY: $relatedTo requires `key` to be a relation field name.",
            operator: "$relatedTo",
            reason: :invalid_key,
          )
        end
        object_id = related_to_object_id(val)
        unless object_id.is_a?(String) && RELATED_TO_OBJECT_ID_RE.match?(object_id)
          raise ConstraintSecurityError.new(
            "SECURITY: $relatedTo requires the owning object's objectId to be a " \
            "plain objectId string.",
            operator: "$relatedTo",
            reason: :invalid_object_id,
          )
        end
        assert_embedded_class_accessible!("$relatedTo", owning_class, agent: agent)
        translate_value(val, depth: depth, agent: agent)
      end

      # objectId shape accepted for a `$relatedTo` owning object (the same
      # character set the agent tools accept for an object_id argument).
      RELATED_TO_OBJECT_ID_RE = /\A[A-Za-z0-9_-]{1,32}\z/.freeze

      # Field-name shape accepted for a `$relatedTo` relation key.
      RELATED_TO_KEY_RE = /\A[A-Za-z][A-Za-z0-9_]{0,127}\z/.freeze

      # The objectId of a `$relatedTo` constraint's owning object, in
      # whichever of the forms {.related_to_owning_class} accepts. Returns
      # the raw value (possibly a Hash) so the caller can reject non-Strings.
      def related_to_object_id(val)
        return nil unless val.is_a?(Hash)
        obj = val["object"] || val[:object]
        return obj.id if obj.respond_to?(:parse_class) && obj.respond_to?(:id)
        case obj
        when Hash
          o = obj.transform_keys(&:to_s)
          o["objectId"]
        when String
          obj.include?("$") ? obj.split("$", 2).last : nil
        end
      end

      # Extract the Parse class name of a `$relatedTo` constraint's owning
      # object from its `object` slot, which may be a Parse::Pointer, a Parse
      # pointer/relation hash (`{__type:, className:, objectId:}`, string or
      # symbol keys), or a storage-form string (`"ClassName$objectId"`).
      # Returns nil when no class can be resolved so the caller can fail closed.
      def related_to_owning_class(val)
        return nil unless val.is_a?(Hash)
        obj = val["object"] || val[:object]
        return obj.parse_class if obj.respond_to?(:parse_class)
        case obj
        when Hash
          o = obj.transform_keys(&:to_s)
          cn = o["className"]
          cn.nil? || cn.to_s.empty? ? nil : cn
        when String
          obj.include?("$") ? obj.split("$", 2).first : nil
        end
      end

      # Hook into the agent-side accessibility check when the agent
      # module is loaded; in pure-unit contexts where `Parse::Agent::Tools`
      # has not been loaded, default to a no-op rather than raising —
      # the strict check is enforced wherever the agent dispatches.
      def assert_embedded_class_accessible!(op, class_name, agent: nil)
        if defined?(Parse::Agent::Tools) && Parse::Agent::Tools.respond_to?(:assert_class_accessible!)
          begin
            Parse::Agent::Tools.assert_class_accessible!(class_name, agent: agent)
          rescue Parse::Agent::AccessDenied
            # Preserve the original AccessDenied so the upstream rescue in
            # Parse::Agent#execute maps it to `error_code: :access_denied` with
            # the correct `denial_kind:` (`:hidden_class`, `:class_filter`, etc.)
            # in the audit payload. Wrapping it as ConstraintSecurityError would
            # collapse it to the generic `:security_blocked` code and erase the
            # SOC-relevant subcode.
            raise
          rescue StandardError => e
            raise ConstraintSecurityError.new(
              "SECURITY: operator '#{op}' references inaccessible className " \
              "'#{class_name}': #{e.message}",
              operator: op,
              reason: :cross_class_denied,
            )
          end
        end
      end

      # Check if hash represents a Parse type
      def parse_type?(hash)
        return false unless hash.is_a?(Hash)
        type = hash["__type"] || hash[:__type]
        %w[Pointer Date File GeoPoint Bytes Polygon Relation].include?(type)
      end

      # NEW-TOOLS-7: validate $regex / $options operands.
      #
      # MongoDB's regex engine is PCRE (not RE2), so adversarial patterns
      # with nested quantifiers (`(a+)+`, `(a*)*`, `(.|.)+`) cause
      # catastrophic backtracking — quadratic-to-exponential matching
      # cost per document. The agent surface lacks a per-pattern
      # complexity gate at the Mongo level, so refuse the worst shapes
      # at the SDK boundary. Three checks:
      #
      #   1. $regex must be a String. No Hash/Array/Numeric values.
      #   2. Pattern length ≤ MAX_REGEX_PATTERN_LENGTH (256 chars).
      #   3. Pattern must pass Parse::RegexSecurity.validate!, which
      #      parses it and refuses repeated groups holding a quantifier,
      #      alternation, or backreference, inline comments, and extended
      #      mode.
      #
      # For $options:
      #
      #   1. Must be a String.
      #   2. Length ≤ 8 (defensive — real-world usage is 0-3 chars).
      #   3. Every character must appear in ALLOWED_REGEX_OPTIONS (imsu).
      #      The extended `x` flag is rejected.
      #
      # @raise [ConstraintSecurityError] on any rule violation.
      def assert_regex_operand_safe!(op, val)
        if op == "$regex"
          unless val.is_a?(String)
            raise ConstraintSecurityError.new(
              "$regex value must be a String (got #{val.class})",
              operator: op,
              reason: :invalid_regex,
            )
          end
          if val.length > MAX_REGEX_PATTERN_LENGTH
            raise ConstraintSecurityError.new(
              "$regex pattern length #{val.length} exceeds " \
              "#{MAX_REGEX_PATTERN_LENGTH} character cap. " \
              "Narrow the pattern (e.g. anchored prefix `^xyz`) or filter " \
              "via a non-regex constraint.",
              operator: op,
              reason: :regex_too_long,
            )
          end
          unless Parse::RegexSecurity.safe?(val, max_length: MAX_REGEX_PATTERN_LENGTH)
            raise ConstraintSecurityError.new(
              "$regex pattern #{val.inspect} contains a nested quantifier " \
              "or another backtracking-prone construct that can trigger " \
              "catastrophic backtracking on MongoDB's PCRE engine. Rewrite " \
              "the pattern without nested quantifier groups.",
              operator: op,
              reason: :regex_redos,
            )
          end
        elsif op == "$options"
          unless val.is_a?(String)
            raise ConstraintSecurityError.new(
              "$options value must be a String (got #{val.class})",
              operator: op,
              reason: :invalid_regex,
            )
          end
          if val.length > 8
            raise ConstraintSecurityError.new(
              "$options string is suspiciously long (#{val.length} chars).",
              operator: op,
              reason: :invalid_regex,
            )
          end
          unrecognized = val.chars.reject { |c| ALLOWED_REGEX_OPTIONS.include?(c) }
          unless unrecognized.empty?
            raise ConstraintSecurityError.new(
              "$options contains disallowed flag(s) " \
              "#{unrecognized.uniq.inspect}. Allowed flags: " \
              "#{ALLOWED_REGEX_OPTIONS.chars.inspect}. The extended " \
              "`x` flag is rejected.",
              operator: op,
              reason: :invalid_regex,
            )
          end
        end
      end

      # Refuse field-name keys that reference internal Parse Server columns.
      # Applies to every top-level key in a where: constraint hash. Operators
      # ($xxx) bypass this check — they are validated separately by
      # validate_operator!.
      #
      # @param key [String] a non-operator constraint key.
      # @raise [ConstraintSecurityError] when the key is in DENIED_WHERE_KEYS
      #   or starts with a DENIED_WHERE_KEY_PREFIXES entry.
      def assert_where_key_permitted!(key)
        return if key.start_with?("$") # operators handled separately

        k = key.to_s
        # `_p_` is stripped by the tools' wire-name resolution, so
        # `_p_sessionToken` must be checked as `sessionToken`.
        bare = k.sub(/\A_p_/, "")
        candidates = [k, k.split(".", 2).first, bare, bare.split(".", 2).first]
        wire = begin
            columnize(k)
          rescue StandardError
            nil
          end
        candidates.push(wire, wire.split(".", 2).first) if wire.is_a?(String)
        bare_wire = begin
            columnize(bare)
          rescue StandardError
            nil
          end
        candidates.push(bare_wire, bare_wire.split(".", 2).first) if bare_wire.is_a?(String)
        if candidates.any? { |c| denied_field_name?(c) }
          raise ConstraintSecurityError.new(
            "SECURITY: Field key '#{k}' is an internal Parse Server column and " \
            "must not appear in a where: constraint or order: field. Querying against this field " \
            "creates an oracle that can exfiltrate credential or token data via " \
            "count deltas.",
            operator: k,
            reason: :denied_internal_field,
          )
        end
      end

      # @param name [String]
      # @return [Boolean] true when the name is a denied internal column.
      def denied_field_name?(name)
        DENIED_WHERE_KEYS.include?(name) ||
          DENIED_WHERE_KEY_PREFIXES.any? { |prefix| name.start_with?(prefix) }
      end

      # @param agent [Parse::Agent, nil]
      # @return [Boolean] true for an agent with a session-token, acl_user,
      #   or acl_role scope, or one running in client mode (no master key).
      def agent_scoped?(agent)
        return false if agent.nil?
        (agent.respond_to?(:requires_mongo_direct?) && agent.requires_mongo_direct?) ||
          (agent.respond_to?(:client_mode?) && agent.client_mode?)
      end

      # Validate an operator is allowed (strict whitelist enforcement).
      #
      # @param op [String] the operator to validate
      # @raise [ConstraintSecurityError] if operator is blocked
      # @raise [InvalidOperatorError] if operator is unknown
      def validate_operator!(op, agent = nil)
        op_str = op.to_s

        # `$text` matches against the class's text index, which can cover
        # protectedFields and fields the caller cannot read, so the rows
        # it returns reveal their contents (Parse Server
        # GHSA-cv64-vhp5-qhhv, not fixed in a stable release). Refused for
        # any agent that is not a master-key agent.
        if op_str == "$text" && agent_scoped?(agent)
          raise ConstraintSecurityError.new(
            "SECURITY: Operator '$text' is not allowed for a scoped or client-mode " \
            "agent: a text index can cover fields the agent cannot read.",
            operator: op_str,
            reason: :text_search_scoped,
          )
        end

        # Check blocklist FIRST - these are security violations
        if BLOCKED_OPERATORS.include?(op_str)
          raise ConstraintSecurityError.new(
            "SECURITY: Operator '#{op_str}' is blocked - it allows arbitrary code execution. " \
            "This operator is not allowed regardless of permission level.",
            operator: op_str,
            reason: :code_execution,
          )
        end

        # Strict whitelist validation - reject anything unknown
        unless ALLOWED_OPERATORS.include?(op_str)
          raise InvalidOperatorError.new(
            "Unknown query operator '#{op_str}' is not allowed. " \
            "Allowed operators: #{ALLOWED_OPERATORS.join(", ")}",
            operator: op_str,
          )
        end
      end

      # Convert field name to Parse column format (camelCase with lowercase first letter)
      # Matches Parse::Query.field_formatter behavior
      def columnize(field)
        return field if field.start_with?("_") # Preserve special fields like _User

        class_name = Fiber[CLASS_SCOPE_KEY]
        if class_name && !class_name.empty? && defined?(Parse::Agent::MetadataRegistry)
          root, rest = field.to_s.split(".", 2)
          wire = Parse::Agent::MetadataRegistry.wire_field_names(class_name, [root]).first || root
          return rest ? "#{wire}.#{rest}" : wire
        end

        # Convert snake_case to camelCase
        field.to_s.gsub(/_([a-z])/) { ::Regexp.last_match(1).upcase }
             .sub(/^([A-Z])/) { ::Regexp.last_match(1).downcase }
      end
    end
  end
end
