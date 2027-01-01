# encoding: UTF-8
# frozen_string_literal: true

require_relative "constraint"

# Each constraint type is a subclass of Parse::Constraint
# We register each keyword (which is the Parse query operator)
# and the local operator we want to use. Each of the registered local
# operators are added as methods to the Symbol class.
# For more information: https://parse.com/docs/rest/guide#queries
# For more information about the query design pattern from DataMapper
# that inspired this, see http://datamapper.org/docs/find.html

module Parse
  # Security module for validating regex patterns to prevent ReDoS attacks.
  # MongoDB uses PCRE which is susceptible to catastrophic backtracking.
  module RegexSecurity
    # Maximum allowed length for regex patterns
    MAX_PATTERN_LENGTH = 500

    # `$options` flags accepted on a caller-supplied `$regex`:
    # case-insensitive, multiline, dot-all, and Unicode (`u`, emitted by the
    # unicode form of the regex constraints). The extended flag `x` is
    # refused: it turns whitespace and `#` into comments, which can hide a
    # quantifier from any check that reads the pattern text. Parse Server
    # accepts `x`; this SDK refuses it on input it did not build.
    ALLOWED_OPTIONS = "imsu"

    # A literal text optionally anchored or wrapped in `.*`: what
    # `starts_with`, `ends_with`, and `contains` build from escaped input.
    # Every regex metacharacter in the body is backslash-escaped, so the
    # pattern cannot backtrack catastrophically.
    LITERAL_BODY = /\A(?:\\.|[^\\.^$|?*+()\[\]{}])*\z/m

    # Largest repeat count PCRE accepts in `{n}` / `{n,m}`.
    MAX_REPEAT_COUNT = 65_535

    # Most unbounded or wide-range quantified atoms (`*`, `+`, `{n,}`, or
    # `{n,m}` spanning more than {WIDE_RANGE}) allowed in one sequence
    # before a literal character none of them can match. Adjacent
    # overlapping runs such as `\d+\d+\d+\d+` or `.*a.*a.*a.*a` backtrack
    # polynomially, which at a few hundred characters per document costs as
    # much as the nested shapes the checker refuses.
    MAX_WIDE_RUN = 3

    # A `{n,m}` range wider than this counts as wide.
    WIDE_RANGE = 16

    # Raised by {Parser} for a pattern the checker refuses or cannot read.
    # @!visibility private
    class Refused < StandardError; end

    # @!visibility private
    # A small reader for the PCRE pattern language, enough to find the
    # shapes that backtrack catastrophically. It builds a tree of
    # alternations, sequences, and quantified items, and refuses anything
    # it does not understand (fail closed).
    #
    # Node shapes:
    #   [:alt, [seq, ...]]           alternation (one seq per branch)
    #   [:seq, [item, ...]]          concatenation
    #   item = { atom:, quant: }     quant is nil or { min:, max: } (max nil = unbounded)
    #   atom = [:char] | [:dot] | [:anchor] | [:backref] | [:group, alt]
    class Parser
      def initialize(source)
        @src = source
        @pos = 0
      end

      # @return [Array] the parsed tree.
      def parse
        tree = parse_alt
        refuse("unbalanced ')'") if @pos < @src.length
        tree
      end

      private

      def refuse(reason)
        raise Refused, reason
      end

      def peek(offset = 0)
        @src[@pos + offset]
      end

      def parse_alt
        branches = [parse_seq]
        while peek == "|"
          @pos += 1
          branches << parse_seq
        end
        [:alt, branches]
      end

      def parse_seq
        items = []
        while @pos < @src.length && peek != "|" && peek != ")"
          start = @pos
          atom = parse_atom
          next if atom.nil?
          text = @src[start...@pos]
          quant = parse_quant
          if quant && (atom.first == :anchor)
            refuse("quantifier on an anchor or assertion")
          end
          items << { atom: atom, quant: quant, text: text }
        end
        [:seq, items]
      end

      def parse_atom
        c = peek
        case c
        when "("
          parse_group
        when "["
          parse_class
          [:char]
        when "\\"
          parse_escape
        when "."
          @pos += 1
          [:dot]
        when "^", "$"
          @pos += 1
          [:anchor]
        when "*", "+", "?"
          refuse("quantifier with nothing to repeat")
        when "{"
          if quantifier_at?(@pos)
            refuse("quantifier with nothing to repeat")
          end
          # `{ 2,}` is literal text on the PCRE2 that MongoDB bundles today,
          # but newer PCRE2 releases read it as a repeat count. Refuse it so
          # an upgrade cannot turn it into an unchecked quantifier.
          spaced = @src[@pos..].match(/\A\{[ \d,]*\}/)
          if spaced && spaced[0].include?(" ") && spaced[0].match?(/\d/)
            refuse("whitespace inside a repeat count")
          end
          @pos += 1
          [:char]
        else
          @pos += 1
          [:char]
        end
      end

      def parse_escape
        @pos += 1
        c = peek
        refuse("trailing backslash") if c.nil?
        @pos += 1
        case c
        when "Q"
          close = @src.index("\\E", @pos)
          @pos = close ? close + 2 : @src.length
          [:char]
        when "1".."9"
          @pos += 1 while peek && peek.match?(/\d/)
          [:backref]
        when "k"
          skip_braced_name
          [:backref]
        when "g"
          # `\g<n>`, `\g'n'`, and `\g<name>` call a group again (its
          # quantifiers included), like `(?1)`; `\g{n}` and `\gN` are
          # backreferences.
          refuse("subroutine call \\g<...> is not allowed") if peek == "<" || peek == "'"
          skip_braced_name
          [:backref]
        when "p", "P", "x", "o", "N"
          skip_braced_name if peek == "{"
          [:char]
        when "c"
          @pos += 1
          [:char]
        when "b", "B", "A", "z", "Z", "G", "K"
          [:anchor]
        else
          [:char]
        end
      end

      def skip_braced_name
        open = peek
        close = { "{" => "}", "<" => ">", "'" => "'" }[open]
        if close
          finish = @src.index(close, @pos + 1)
          refuse("unterminated escape") if finish.nil?
          @pos = finish + 1
        else
          @pos += 1 while peek && peek.match?(/[-+\d]/)
        end
      end

      def parse_class
        @pos += 1
        @pos += 1 if peek == "^"
        if peek == "]"
          @pos += 1
        end
        loop do
          c = peek
          refuse("unterminated character class") if c.nil?
          if c == "\\"
            @pos += 2
          elsif c == "[" && %w[: . =].include?(peek(1))
            # PCRE2 reads `[:name:]` (and `[.x.]`, `[=x=]`) only when it is
            # complete right here; otherwise `[` is a literal and the next
            # `]` closes the class.
            posix = @src[@pos..].match(/\A\[([:.=])\^?[a-zA-Z]+\1\]/)
            @pos += posix ? posix[0].length : 1
          elsif c == "]"
            @pos += 1
            break
          else
            @pos += 1
          end
        end
      end

      def parse_group
        @pos += 1
        kind = :capture
        if peek == "?"
          @pos += 1
          c = peek
          case c
          when ":", ">", "|"
            @pos += 1
            kind = :group
          when "=", "!"
            @pos += 1
            kind = :lookaround
          when "<"
            if peek(1) == "=" || peek(1) == "!"
              @pos += 2
              kind = :lookaround
            else
              skip_group_name(">")
            end
          when "P"
            @pos += 1
            refuse("unsupported group construct") unless peek == "<"
            skip_group_name(">")
          when "'"
            skip_group_name("'")
          when "#"
            refuse("inline comment (?#...)")
          else
            return parse_inline_flags
          end
        end
        body = parse_alt
        refuse("unbalanced '('") unless peek == ")"
        @pos += 1
        [:group, body, kind]
      end

      def skip_group_name(close)
        finish = @src.index(close, @pos + 1)
        refuse("unterminated group name") if finish.nil?
        @pos = finish + 1
      end

      # `(?flags)` or `(?flags:...)`, where flags are `on-off`. The
      # extended flag turned on is refused; anything that is not a flag
      # group (recursion, conditionals, callouts) is refused too.
      def parse_inline_flags
        start = @pos
        @pos += 1 while peek && peek.match?(/[a-zA-Z^-]/)
        flags = @src[start...@pos]
        refuse("unsupported group construct (?#{peek})") if flags.empty?
        on = flags.sub(/\A\^/, "").split("-", 2).first.to_s
        refuse("extended mode (?x) is not allowed") if on.include?("x")
        unless flags.match?(/\A\^?[imsnUJ]*(?:-[imsnUJ]*)?\z/) || flags.match?(/\A\^?[imsxnUJ]*-[imsxnUJ]*\z/)
          refuse("unsupported inline flags (?#{flags})")
        end
        if peek == ")"
          @pos += 1
          return nil
        end
        refuse("unsupported group construct") unless peek == ":"
        @pos += 1
        body = parse_alt
        refuse("unbalanced '('") unless peek == ")"
        @pos += 1
        [:group, body, :group]
      end

      def quantifier_at?(idx)
        m = scan_brace_quantifier(idx)
        !m.nil? && !(m[0].empty? && m[2].empty?)
      end

      # Read a `{n}`, `{n,}`, `{,m}`, or `{n,m}` count starting at `idx` with a
      # linear scan. Returns `[min_digits, comma, max_digits, length]`, or nil
      # when the text there is not a complete count.
      def scan_brace_quantifier(idx)
        return nil unless @src[idx] == "{"
        i = idx + 1
        j = i
        j += 1 while j < @src.length && @src[j].match?(/\d/)
        min_digits = @src[i...j]
        comma = ""
        if @src[j] == ","
          comma = ","
          j += 1
        end
        k = j
        k += 1 while k < @src.length && @src[k].match?(/\d/)
        max_digits = @src[j...k]
        return nil unless @src[k] == "}"
        [min_digits, comma, max_digits, k - idx + 1]
      end

      def parse_quant
        c = peek
        quant = case c
          when "*" then @pos += 1; { min: 0, max: nil }
          when "+" then @pos += 1; { min: 1, max: nil }
          when "?" then @pos += 1; { min: 0, max: 1 }
          when "{"
            m = scan_brace_quantifier(@pos)
            return nil if m.nil? || (m[0].empty? && m[2].empty?)
            @pos += m[3]
            min = m[0].empty? ? 0 : m[0].to_i
            max = if m[1].empty? then min
              elsif m[2].empty? then nil
              else m[2].to_i
              end
            if min > MAX_REPEAT_COUNT || (max && max > MAX_REPEAT_COUNT)
              refuse("repeat count above #{MAX_REPEAT_COUNT}")
            end
            refuse("repeat range out of order") if max && max < min
            { min: min, max: max }
          end
        return nil if quant.nil?
        @pos += 1 if peek == "?" || peek == "+"
        refuse("stacked quantifiers") if %w[* + ?].include?(peek) || (peek == "{" && quantifier_at?(@pos))
        quant
      end
    end

    class << self
      # Validates a regex pattern for potential ReDoS vulnerabilities.
      #
      # Escaped literal text (what `starts_with`, `ends_with`, and
      # `contains` build) always passes; its length cap is
      # `2 * max_length + 4` because escaping can double it. Any other
      # pattern is parsed and refused when it contains a shape that
      # backtracks catastrophically on PCRE:
      #
      # * a group repeated more than once (`+`, `*`, `{n,}`, `{n}` or
      #   `{n,m}` with a top above 1) whose body holds a quantifier, an
      #   alternation, or a backreference: `(a+)+`, `(a|aa)+`, `((a+))+`,
      #   `(a+){2,}`, `(a+){20}`;
      #   A repeated group stays allowed when each repeat cannot split its
      #   input more than one way: an alternation of fixed literals with
      #   distinct first characters (`(foo|bar)+`), or a literal separator
      #   next to one quantified atom that cannot match it
      #   (`(-[a-z0-9]+)*`, `(\.[\w-]+)+`, `([\w-]+\.)+`);
      # * two adjacent unbounded `.*` / `.+` with more pattern after them;
      # * more than three unbounded or wide quantified atoms in a row with
      #   no literal between them that they cannot match
      #   (`\d+\d+\d+\d+`, `.*a.*a.*a.*a`); groups without a quantifier are
      #   read as part of the surrounding sequence;
      # * a subroutine call (`\g<1>`), whitespace inside a repeat count
      #   (`{ 2,}`), which newer PCRE2 reads as a quantifier;
      # * an inline comment `(?#...)`, extended mode (`(?x)` or a Regexp
      #   with `Regexp::EXTENDED`), recursion, conditionals, or anything
      #   else the reader does not recognize, and unbalanced patterns.
      #
      # Repeats of a single atom (`.{1,255}`, `\d{1,100}`, `x{1000}`, `a+`)
      # and lookarounds without such a shape inside (`^(?!test)`) pass.
      # @param pattern [String, Regexp] the pattern to validate
      # @param max_length [Integer] maximum allowed pattern length
      # @raise [ArgumentError] if the pattern is potentially dangerous
      # @return [String] the validated pattern string
      def validate!(pattern, max_length: MAX_PATTERN_LENGTH)
        if pattern.is_a?(Regexp) && (pattern.options & Regexp::EXTENDED) != 0
          raise ArgumentError, "Regex pattern uses extended mode (the x flag), which is not allowed: " \
                               "it can hide quantifiers in comments. Pattern: #{pattern.source.inspect}"
        end
        pattern_str = pattern.is_a?(Regexp) ? pattern.source : pattern.to_s
        literal = literal_pattern?(pattern_str)
        cap = literal ? (2 * max_length) + 4 : max_length

        if pattern_str.length > cap
          raise ArgumentError, "Regex pattern too long (#{pattern_str.length} chars, max #{cap}). " \
                               "Long patterns can cause performance issues."
        end

        return pattern_str if literal

        reason = begin
            check_tree(Parser.new(pattern_str).parse)
          rescue Refused => e
            e.message
          end
        if reason
          raise ArgumentError, "Regex pattern contains potentially dangerous constructs that could cause " \
                               "ReDoS (Regular Expression Denial of Service): #{reason}. Pattern: #{pattern_str.inspect}"
        end

        pattern_str
      end

      # Whether a pattern is escaped literal text, optionally anchored
      # (`^text`, `text$`) or wrapped in `.*` (`.*text.*`). A pattern that is
      # only `.*` wrappers (`.*.*`) is not literal text.
      # @param pattern_str [String]
      # @return [Boolean]
      def literal_pattern?(pattern_str)
        body = pattern_str.dup
        dot_prefix = false
        if body.start_with?("^")
          body = body[1..]
        elsif body.start_with?(".*")
          body = body[2..]
          dot_prefix = true
        end
        dot_suffix = false
        if body.end_with?(".*") && !body.end_with?("\\.*")
          body = body[0..-3]
          dot_suffix = true
        elsif body.end_with?("$") && !body.end_with?("\\$")
          body = body[0..-2]
        end
        return false if dot_prefix && dot_suffix && body.empty?
        LITERAL_BODY.match?(body)
      end

      # Validates `$options` flags against {ALLOWED_OPTIONS}.
      # @param options [Object]
      # @raise [ArgumentError] on a non-String or an unknown flag.
      def validate_options!(options)
        unless options.is_a?(String)
          raise ArgumentError, "Regex $options must be a String (got #{options.class})."
        end
        bad = options.chars.uniq.reject { |c| ALLOWED_OPTIONS.include?(c) }
        unless bad.empty?
          raise ArgumentError, "Regex $options contains unsupported flags #{bad.join.inspect}. " \
                               "Allowed: #{ALLOWED_OPTIONS.chars.join(", ")}."
        end
        options
      end

      # Validates every `$regex` (and its `$options`) inside a compiled where
      # clause, at any depth: field values, `$not` / `$elemMatch` wrappers,
      # and `$or` / `$and` / `$nor` branches, plus Regexp and BSON regex
      # values anywhere (equality, `$not`, `$in`, `$nin`, `$all`). SDK
      # routing markers (`__` keys) are skipped. Literal patterns built from
      # escaped input pass.
      # @param node [Object] a compiled where clause or part of one.
      # @raise [ArgumentError] when a pattern or its options are unsafe.
      # @return [void]
      def validate_where!(node)
        case node
        when Hash
          node.each do |key, value|
            key_str = key.to_s
            next if key_str.start_with?("__")
            if key_str == "$regex"
              value.is_a?(String) ? validate!(value) : validate_where!(value)
            elsif key_str == "$options" && (node.key?("$regex") || node.key?(:$regex))
              validate_options!(value)
            else
              validate_where!(value)
            end
          end
        when Array
          node.each { |item| validate_where!(item) }
        when Regexp
          # A Regexp value (equality, `$not`, `$in`) is a regex match too.
          validate!(node)
        else
          if defined?(BSON::Regexp::Raw) && node.is_a?(BSON::Regexp::Raw)
            if node.options.to_s.include?("x")
              raise ArgumentError, "Regex pattern uses extended mode (the x flag), which is not allowed."
            end
            validate!(node.pattern.to_s)
          end
        end
        nil
      end

      # @!visibility private
      # The first refused shape in a parsed pattern, or nil.
      def check_tree(node)
        case node.first
        when :alt
          node[1].each do |seq|
            reason = check_tree(seq)
            return reason if reason
          end
        when :seq
          items = node[1]
          reason = wide_run_reason(flatten_items(items))
          return reason if reason
          items.each_with_index do |item, idx|
            atom = item[:atom]
            quant = item[:quant]
            if atom.first == :group
              if repeats?(quant) && complex?(atom[1]) && !separated_repeat?(atom[1])
                return "a repeated group contains a quantifier, alternation, or backreference"
              end
              reason = check_tree(atom[1])
              return reason if reason
            end
            nxt = items[idx + 1]
            if unbounded_dot?(item) && nxt && unbounded_dot?(nxt) &&
               !items[(idx + 2)..].all? { |rest| rest[:atom].first == :anchor }
              return "adjacent unbounded .* or .+ followed by more pattern"
            end
          end
        end
        nil
      end
      private :check_tree

      # @!visibility private
      # The sequence with non-repeated, non-lookaround groups spliced in,
      # so `(?:.*)(?:.*)` reads as `.*.*`.
      def flatten_items(items)
        items.flat_map do |item|
          atom = item[:atom]
          if atom.first == :group && item[:quant].nil? && atom[2] != :lookaround && atom[1][1].length == 1
            flatten_items(atom[1][1].first[1])
          else
            [item]
          end
        end
      end
      private :flatten_items

      # @!visibility private
      def wide?(item)
        quant = item[:quant]
        !quant.nil? && (quant[:max].nil? || quant[:max] - quant[:min] > WIDE_RANGE)
      end
      private :wide?

      # @!visibility private
      # A refusal reason when more than {MAX_WIDE_RUN} wide atoms appear
      # without a literal character between them that none of the wide
      # atoms in the sequence can match.
      def wide_run_reason(items)
        wide_items = items.select { |item| wide?(item) }
        return nil if wide_items.length <= MAX_WIDE_RUN
        count = 0
        items.each do |item|
          if wide?(item)
            count += 1
            return "more than #{MAX_WIDE_RUN} unbounded or wide quantifiers in a row" if count > MAX_WIDE_RUN
          elsif (ch = literal_char(item)) && wide_items.none? { |w| atom_matches?(w, ch) }
            count = 0
          end
        end
        nil
      end
      private :wide_run_reason

      # @!visibility private
      # The character a single unquantified literal atom matches (`a`, `-`,
      # `\.`), or nil.
      def literal_char(item)
        return nil unless item[:quant].nil? && item[:atom] == [:char]
        text = item[:text].to_s
        if text.length == 1 && !text.match?(/[\\.\[\]()|?*+{}^$]/)
          text
        elsif (m = text.match(/\A\\([^A-Za-z0-9])\z/))
          m[1]
        end
      end
      private :literal_char

      # Shorthand classes the membership check understands, as ASCII sets.
      # Characters outside ASCII never reach this check: {#literal_char}
      # only yields ASCII punctuation, letters, and digits.
      SHORTHAND_CLASSES = {
        "d" => ->(c) { c.match?(/\A[0-9]\z/) },
        "w" => ->(c) { c.match?(/\A[A-Za-z0-9_]\z/) },
        "s" => ->(c) { c.match?(/\A[ \t\r\n\f\v]\z/) },
      }.freeze

      # @!visibility private
      # Whether an atom (ignoring its quantifier) can match `ch` in either
      # case. Anything that cannot be checked counts as a match.
      #
      # The pattern text is never compiled with Ruby's Regexp: the caller's
      # pattern is meant for MongoDB's PCRE engine, and compiling attacker
      # text with Onigmo exposes the regexp-compiler memory-safety bugs
      # fixed in Ruby 3.3.13, 3.4.12, and 4.0.9 (GitLab CVE-2026-89078 and
      # related). Membership is decided from the parsed atom instead: a
      # literal, a `\<punct>` escape, `\d \w \s` and their negations, or
      # a character class built from those and ranges.
      def atom_matches?(item, ch)
        atom = item[:atom]
        return true if atom == [:dot]
        return true unless atom == [:char]
        variants = [ch, ch.swapcase, ch.downcase(:fold), ch.upcase].uniq
        text = item[:text].to_s
        if text.start_with?("[")
          class_matches?(text, variants)
        else
          single = single_matcher(text)
          single.nil? || variants.any? { |c| single.call(c) }
        end
      end
      private :atom_matches?

      # @!visibility private
      # A predicate for one non-class atom's text, or nil when it cannot be
      # checked (the caller then counts it as a match).
      def single_matcher(text)
        if text.length == 1 && !"\\.[]()|?*+{}^$".include?(text)
          ->(c) { c == text }
        elsif text.length == 2 && text.start_with?("\\")
          code = text[1]
          if SHORTHAND_CLASSES.key?(code)
            SHORTHAND_CLASSES[code]
          elsif SHORTHAND_CLASSES.key?(code.downcase)
            ->(c) { !SHORTHAND_CLASSES[code.downcase].call(c) }
          elsif !code.match?(/[A-Za-z0-9]/)
            ->(c) { c == code }
          end
        end
      end
      private :single_matcher

      # @!visibility private
      # Whether a `[...]` class can match any of `variants`. Members are
      # literals, `\<punct>` escapes, `\d \w \s` (and negations), and
      # `a-z` ranges; any other construct (POSIX classes, `\p{...}`, nested
      # sets) makes the class count as a match.
      def class_matches?(text, variants)
        body = text[1...-1].to_s
        negated = body.start_with?("^")
        body = body[1..] if negated
        members = []
        i = 0
        while i < body.length
          c = body[i]
          if c == "\\"
            code = body[i + 1]
            return true if code.nil?
            if SHORTHAND_CLASSES.key?(code.downcase)
              members << single_matcher("\\#{code}")
              i += 2
              next
            end
            return true if code.match?(/[A-Za-z0-9]/)
            lo = code
            i += 2
          elsif c == "["
            return true
          else
            lo = c
            i += 1
          end
          if body[i] == "-" && i + 1 < body.length
            hi = body[i + 1]
            return true if hi == "\\" || hi == "["
            # Members are plain data, not closures: a lambda built inside
            # this loop would close over the loop's variables and see only
            # their last values.
            members << [:range, lo, hi]
            i += 2
          else
            members << [:literal, lo]
          end
        end
        member = lambda do |v|
          members.any? do |m|
            case m
            when Proc then m.call(v)
            when Array
              m[0] == :range ? (v >= m[1] && v <= m[2]) : v == m[1]
            end
          end
        end
        negated ? !variants.all?(&member) : variants.any?(&member)
      end
      private :class_matches?

      # @!visibility private
      # A repeated group body that cannot split its input more than one way
      # per repeat, so repeating it is safe:
      #
      # * an alternation of fixed literal strings whose first characters
      #   differ, compared case-insensitively because the pattern may run
      #   with the `i` option or `(?i)` (`(foo|bar)+`, but not `(a|Aa)+`);
      # * a mandatory literal separator next to one quantified atom that
      #   cannot match it (`(-[a-z0-9]+)*`, `(\.[\w-]+)+`, `([\w-]+\.)+`).
      def separated_repeat?(body)
        branches = body[1]
        if branches.length > 1
          firsts = branches.map do |seq|
            items = seq[1]
            return false if items.empty?
            chars = items.map { |item| literal_char(item) }
            return false if chars.any?(&:nil?)
            chars.first.downcase(:fold)
          end
          return firsts.uniq.length == firsts.length
        end
        items = branches.first[1]
        return false unless items.length == 2
        sep, run = items
        sep, run = run, sep if literal_char(sep).nil?
        ch = literal_char(sep)
        return false if ch.nil?
        return false unless run[:quant] && (run[:atom] == [:char] || run[:atom] == [:dot])
        !atom_matches?(run, ch)
      end
      private :separated_repeat?

      # @!visibility private
      def repeats?(quant)
        !quant.nil? && (quant[:max].nil? || quant[:max] > 1)
      end
      private :repeats?

      # @!visibility private
      def unbounded_dot?(item)
        item[:atom].first == :dot && item[:quant] && item[:quant][:max].nil?
      end
      private :unbounded_dot?

      # @!visibility private
      # Whether a quantifier lets the engine choose how many times to match
      # (`?`, `*`, `+`, `{0,n}`, `{n,m}` with m > n, `{n,}`), so each repeat
      # of an enclosing group can split the input another way. A fixed count
      # (`{3}`) gives no choice.
      def branches?(quant)
        !quant.nil? && (quant[:max].nil? || quant[:max] != quant[:min])
      end
      private :branches?

      # @!visibility private
      # Whether a subtree holds a quantifier that introduces a choice
      # (including an optional `?`, which matches zero or one time), an
      # alternation with more than one branch, or a backreference. Any of
      # these inside a group repeated more than once multiplies the ways a
      # failing match can be retried: `(a?){100}a{100}` backtracks as badly
      # as `(a+)+`.
      def complex?(node)
        case node.first
        when :alt
          return true if node[1].length > 1
          node[1].any? { |seq| complex?(seq) }
        when :seq
          node[1].any? do |item|
            atom = item[:atom]
            branches?(item[:quant]) ||
              atom.first == :backref ||
              (atom.first == :group && complex?(atom[1]))
          end
        else
          false
        end
      end
      private :complex?

      # Checks if a pattern is safe without raising an exception.
      # @param pattern [String, Regexp] the pattern to check
      # @return [Boolean] true if safe, false if potentially dangerous
      def safe?(pattern, max_length: MAX_PATTERN_LENGTH)
        validate!(pattern, max_length: max_length)
        true
      rescue ArgumentError
        false
      end
    end
  end

  class Constraint
    # @!visibility private
    # The constraint value as a list for the array operators (`$in`, `$nin`,
    # `$all`, `$containedBy`). A Set or a finite Range is expanded into its
    # members; before, it was wrapped as a single element (`[Set[1, 2]]`,
    # `["1..3"]`) and matched nothing. A Range that cannot be enumerated
    # (endless, beginless, or Float bounds) raises ArgumentError; use
    # `:field.between` for a numeric interval.
    # @return [Array]
    def list_value
      raw = @value
      if raw.is_a?(Set)
        raw = raw.to_a
      elsif raw.is_a?(Range)
        unless raw.begin.respond_to?(:succ) && !raw.end.nil?
          raise ArgumentError,
                "Cannot expand #{raw.inspect} into a list for #{key}. " \
                "Pass an Array, or use :field.between for an interval."
        end
        raw = raw.to_a
      end
      val = self.class.formatted_value(raw)
      val = [val].compact unless val.is_a?(Array)
      val
    end

    # A constraint for matching by a specific objectId value.
    #
    #  # where this Parse object equals the object in the column `field`.
    #  q.where :field => Parse::Pointer("Field", "someObjectId")
    #  # alias, shorthand when we infer `:field` maps to `Field` parse class.
    #  q.where :field.pointer_id => "someObjectId"
    #  # "field":{"__type":"Pointer","className":"Field","objectId":"someObjectId"}}
    #
    #  class Artist < Parse::Object
    #  end
    #
    #  class Song < Parse::Object
    #    belongs_to :artist
    #  end
    #
    #  artist = Artist.first # get any artist
    #  artist_id = artist.id # ex. artist.id
    #
    #  # find all songs for this artist object
    #  Song.all :artist => artist
    #
    # In some cases, you do not have the Parse object, but you have its `objectId`.
    # You can use the objectId in the query as follows:
    #
    #  # shorthand if you are using convention. Will infer class `Artist`
    #  Song.all :artist.pointer_id => artist_id
    #
    #  # other approaches, same result
    #  Song.all :artist.pointer_id => artist # safely supported Parse::Pointer
    #  Song.all :artist => Artist.pointer(artist_id)
    #  Song.all :artist => Parse::Pointer.new("Artist", artist_id)
    #
    class ObjectIdConstraint < Constraint
      # @!method pointer_id
      # A registered method on a symbol to create the constraint. The
      # operator is registered as `:id` and installed on `Symbol` as
      # `pointer_id`.
      # @example
      #  q.where :field.pointer_id => "someObjectId"
      #  q.where :field.pointer_id => pointer # safely supported
      # @return [ObjectIdConstraint]
      register :id

      # @return [Hash] the compiled constraint.
      def build
        className = operand.to_parse_class
        value = formatted_value
        # if it is already a pointer value, just return the constraint. Allows for
        # supporting strings, symbols and pointers.
        return { @operation.operand => value } if value.is_a?(Parse::Pointer)

        begin
          klass = className.constantize
        rescue NameError
          klass = Parse::Model.find_class className
        end

        unless klass.present? && klass.is_a?(Parse::Object) == false
          raise ArgumentError, "#{self.class}: No Parse class defined for #{operand} as '#{className}'"
        end

        # allow symbols
        value = value.to_s if value.is_a?(Symbol)

        unless value.is_a?(String) && value.strip.present?
          raise ArgumentError, "#{self.class}: value must be of string type representing a Parse object id."
        end
        # Non-mutating: Symbol#to_s returns a frozen string on Ruby 4.1, and
        # a caller's String should not be modified in place.
        value = value.strip
        return { @operation.operand => klass.pointer(value) }
      end
    end

    # Equivalent to the `$or` Parse query operation. This is useful if you want to
    # find objects that match several queries. We overload the `|` operator in
    # order to have a clean syntax for joining these `or` operations.
    #  or_query = query1 | query2 | query3
    #  query = Player.where(:wins.gt => 150) | Player.where(:wins.lt => 5)
    #
    #  query.or_where :field => value
    #
    class CompoundQueryConstraint < Constraint
      constraint_keyword :$or
      register :or

      # @return [Hash] the compiled constraint.
      def build
        or_clauses = formatted_value
        return { :$or => Array.wrap(or_clauses) }
      end
    end

    # Equivalent to the `$lte` Parse query operation. The alias `on_or_before` is provided for readability.
    #  q.where :field.lte => value
    #  q.where :field.on_or_before => date
    #
    #  q.where :created_at.on_or_before => DateTime.now
    # @see LessThanConstraint
    class LessThanOrEqualConstraint < Constraint
      # @!method lte
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$lte".
      # @example
      #  q.where :field.lte => value
      # @return [LessThanOrEqualConstraint]

      # @!method less_than_or_equal
      # Alias for {lte}
      # @return [LessThanOrEqualConstraint]

      # @!method on_or_before
      # Alias for {lte} that provides better readability when constraining dates.
      # @return [LessThanOrEqualConstraint]
      constraint_keyword :$lte
      register :lte
      register :less_than_or_equal
      register :on_or_before
    end

    # Equivalent to the `$lt` Parse query operation. The alias `before` is provided for readability.
    #  q.where :field.lt => value
    #  q.where :field.before => date
    #
    #  q.where :created_at.before => DateTime.now
    class LessThanConstraint < Constraint
      # @!method lt
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$lt".
      # @example
      #  q.where :field.lt => value
      # @return [LessThanConstraint]

      # @!method less_than
      # # Alias for {lt}.
      # @return [LessThanConstraint]

      # @!method before
      # Alias for {lt} that provides better readability when constraining dates.
      # @return [LessThanConstraint]
      constraint_keyword :$lt
      register :lt
      register :less_than
      register :before
    end

    # Equivalent to the `$gt` Parse query operation. The alias `after` is provided for readability.
    #  q.where :field.gt => value
    #  q.where :field.after => date
    #
    #  q.where :created_at.after => DateTime.now
    # @see GreaterThanOrEqualConstraint
    class GreaterThanConstraint < Constraint
      # @!method gt
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$gt".
      # @example
      #  q.where :field.gt => value
      # @return [GreaterThanConstraint]

      # @!method greater_than
      # # Alias for {gt}.
      # @return [GreaterThanConstraint]

      # @!method after
      # Alias for {gt} that provides better readability when constraining dates.
      # @return [GreaterThanConstraint]
      constraint_keyword :$gt
      register :gt
      register :greater_than
      register :after
    end

    # Equivalent to the `$gte` Parse query operation. The alias `on_or_after` is provided for readability.
    #  q.where :field.gte => value
    #  q.where :field.on_or_after => date
    #
    #  q.where :created_at.on_or_after => DateTime.now
    # @see GreaterThanConstraint
    class GreaterThanOrEqualConstraint < Constraint
      # @!method gte
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$gte".
      # @example
      #  q.where :field.gte => value
      # @return [GreaterThanOrEqualConstraint]

      # @!method greater_than_or_equal
      # # Alias for {gte}.
      # @return [GreaterThanOrEqualConstraint]

      # @!method on_or_after
      # Alias for {gte} that provides better readability when constraining dates.
      # @return [GreaterThanOrEqualConstraint]
      constraint_keyword :$gte
      register :gte
      register :greater_than_or_equal
      register :on_or_after
    end

    # Equivalent to the `$ne` Parse query operation. Where a particular field is not equal to value.
    #  q.where :field.not => value
    class NotEqualConstraint < Constraint
      # @!method not
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$ne".
      # @example
      #  q.where :field.not => value
      # @return [NotEqualConstraint]

      # @!method ne
      # # Alias for {not}.
      # @return [NotEqualConstraint]
      constraint_keyword :$ne
      register :not
      register :ne
    end

    # Provides a mechanism using the equality operator to check for `(undefined)` values.
    # Nullabiliity constraint maps the `$exists` Parse clause to enable checking for
    # existance in a column when performing geoqueries due to a Parse limitation.
    #  q.where :field.null => false
    # @note Parse currently has a bug that if you select items near a location
    #  and want to make sure a different column has a value, you need to
    #  search where the column does not contanin a null/undefined value.
    #  Therefore we override the build method to change the operation to a
    #  {NotEqualConstraint}.
    # @see ExistsConstraint
    class NullabilityConstraint < Constraint
      # @!method null
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.null => true
      # @return [NullabilityConstraint]
      constraint_keyword :$exists
      register :null

      # @return [Hash] the compiled constraint.
      def build
        # if nullability is equal true, then $exists should be set to false

        value = formatted_value
        unless value == true || value == false
          raise ArgumentError, "#{self.class}: Non-Boolean value passed, it must be either `true` or `false`"
        end

        if value == true
          return { @operation.operand => { key => false } }
        else
          #current bug in parse where if you want exists => true with geo queries
          # we should map it to a "not equal to null" constraint
          return { @operation.operand => { Parse::Constraint::NotEqualConstraint.key => nil } }
        end
      end
    end

    # Equivalent to the `#exists` Parse query operation. Checks whether a value is
    # set for key. The difference between this operation and the nullability check
    # is when using compound queries with location.
    #  q.where :field.exists => true
    #
    # @see NullabilityConstraint
    class ExistsConstraint < Constraint
      # @!method exists
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$exists".
      # @example
      #  q.where :field.exists => true
      # @return [ExistsConstraint]
      constraint_keyword :$exists
      register :exists

      # @return [Hash] the compiled constraint.
      def build
        # if nullability is equal true, then $exists should be set to false
        value = formatted_value

        unless value == true || value == false
          raise ArgumentError, "#{self.class}: Non-Boolean value passed, it must be either `true` or `false`"
        end

        return { @operation.operand => { key => value } }
      end
    end

    # Checks whether an array field contains any elements
    #  q.where :field.empty => true
    #
    # @see NullabilityConstraint
    class EmptyConstraint < Constraint
      # @!method empty
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.empty => true
      # @return [ExistsConstraint]
      constraint_keyword :$exists
      register :empty

      # @return [Hash] the compiled constraint.
      def build
        # if nullability is equal true, then $empty should be set to false
        value = formatted_value

        unless value == true || value == false
          raise ArgumentError, "#{self.class}: Non-Boolean value passed, it must be either `true` or `false`"
        end

        return { "#{@operation.operand}.0" => { key => !value } }
      end
    end

    # Equivalent to the `$in` Parse query operation. Checks whether the value in the
    # column field is contained in the set of values in the target array. If the
    # field is an array data type, it checks whether at least one value in the
    # field array is contained in the set of values in the target array.
    #  q.where :field.in => array
    #  q.where :score.in => [1,3,5,7,9]
    #
    # @see ContainsAllConstraint
    # @see NotContainedInConstraint
    class ContainedInConstraint < Constraint
      # @!method in
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$in".
      # @example
      #  q.where :field.in => array
      # @return [ContainedInConstraint]

      # @!method contained_in
      # Alias for {in}
      # @return [ContainedInConstraint]
      # @!method any
      # Alias for {in} - more readable when checking if array contains any of the values
      # @example
      #  q.where :tags.any => ["rock", "pop"]  # has at least one of these tags
      # @return [ContainedInConstraint]
      constraint_keyword :$in
      register :in
      register :contained_in
      register :any

      # @return [Hash] the compiled constraint.
      def build
        val = list_value

        # Convert Parse objects to pointers for array contains queries
        if val.is_a?(Array)
          val = val.map do |item|
            item.respond_to?(:pointer) ? item.pointer : item
          end
        end

        { @operation.operand => { key => val } }
      end
    end

    # Equivalent to the `$nin` Parse query operation. Checks whether the value in
    # the column field is *not* contained in the set of values in the target
    # array. If the field is an array data type, it checks whether at least one
    # value in the field array is *not* contained in the set of values in the
    # target array.
    #
    #  q.where :field.not_in => array
    #  q.where :player_name.not_in => ["Jonathan", "Dario", "Shawn"]
    # @see ContainedInConstraint
    # @see ContainsAllConstraint
    class NotContainedInConstraint < Constraint
      # @!method not_in
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$nin".
      # @example
      #  q.where :field.not_in => array
      # @return [NotContainedInConstraint]

      # @!method nin
      # Alias for {not_in}
      # @return [NotContainedInConstraint]

      # @!method not_contained_in
      # Alias for {not_in}
      # @return [NotContainedInConstraint]
      # @!method none
      # Alias for {not_in} - more readable when checking if array contains none of the values
      # @example
      #  q.where :tags.none => ["rock", "pop"]  # has none of these tags
      # @return [NotContainedInConstraint]
      constraint_keyword :$nin
      register :not_in
      register :nin
      register :not_contained_in
      register :none

      # @return [Hash] the compiled constraint.
      def build
        val = list_value

        # Convert Parse objects to pointers for array contains queries
        if val.is_a?(Array)
          val = val.map do |item|
            item.respond_to?(:pointer) ? item.pointer : item
          end
        end

        { @operation.operand => { key => val } }
      end
    end

    # Equivalent to the $all Parse query operation. Checks whether the value in
    # the column field contains all of the given values provided in the array. Note
    # that the field column should be of type {Array} in your Parse class.
    #
    #  q.where :field.all => array
    #  q.where :array_key.all => [2,3,4]
    #
    # @see ContainedInConstraint
    # @see NotContainedInConstraint
    class ContainsAllConstraint < Constraint
      # @!method all
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$all".
      # @example
      #  q.where :field.all => array
      # @return [ContainsAllConstraint]

      # @!method contains_all
      # Alias for {all}
      # @return [ContainsAllConstraint]

      # @!method superset_of
      # Alias for {all} - semantically clearer when checking if array is a superset
      # @example
      #  q.where :tags.superset_of => ["rock"]  # contains at least "rock" (and possibly more)
      # @return [ContainsAllConstraint]
      constraint_keyword :$all
      register :all
      register :contains_all
      register :superset_of

      # @return [Hash] the compiled constraint.
      def build
        val = list_value
        { @operation.operand => { key => val } }
      end
    end

    # Equivalent to the $containedBy Parse query operation. Matches documents
    # where the array field's values are all within the supplied set (the
    # inverse of {ContainsAllConstraint}: the field must be a *subset* of the
    # provided array). The field column should be of type {Array} in your
    # Parse class.
    #
    #  q.where :field.contained_by => [1, 2, 3]
    #  q.where :tags.contained_by => ["ruby", "rails", "parse"]
    #
    # @see ContainsAllConstraint
    # @see ContainedInConstraint
    class ContainedByConstraint < Constraint
      # @!method contained_by
      # A registered method on a symbol to create the constraint.
      # Maps to Parse operator "$containedBy".
      # @example
      #  q.where :tags.contained_by => ["ruby", "rails"]
      # @return [ContainedByConstraint]
      constraint_keyword :$containedBy
      register :contained_by

      # @return [Hash] the compiled constraint.
      def build
        val = list_value
        { @operation.operand => { key => val } }
      end
    end

    # Array size constraint using MongoDB aggregation.
    # Parse Server does not natively support $size query constraint, so we use
    # MongoDB aggregation pipeline with $expr and $size to check array length.
    #
    #  # Exact size match
    #  q.where :field.array_size => 2
    #  q.where :tags.array_size => 5
    #
    #  # Comparison operators via hash
    #  q.where :tags.array_size => { gt: 3 }      # size > 3
    #  q.where :tags.array_size => { gte: 2 }     # size >= 2
    #  q.where :tags.array_size => { lt: 5 }      # size < 5
    #  q.where :tags.array_size => { lte: 4 }     # size <= 4
    #  q.where :tags.array_size => { ne: 0 }      # size != 0
    #
    #  # Combine for range
    #  q.where :tags.array_size => { gte: 2, lt: 10 }  # 2 <= size < 10
    #
    # @note This constraint uses aggregation pipeline because Parse Server
    #   does not support the $size query operator natively.
    #
    # @note This constraint uses MongoDB aggregation pipeline. While $expr expressions
    #   cannot utilize field indexes, aggregation is efficient for array size operations
    #   that would otherwise require client-side filtering.
    #
    # @see ContainsAllConstraint
    # @see ArraySetEqualsConstraint
    class ArraySizeConstraint < Constraint
      # @!method array_size
      # A registered method on a symbol to create the constraint. The
      # operator is registered as `:size` and installed on `Symbol` as
      # `array_size`.
      # @example
      #  q.where :field.array_size => 2
      #  q.where :field.array_size => { gt: 3, lte: 10 }
      # @return [ArraySizeConstraint]
      register :size

      # Mapping of constraint keys to MongoDB comparison operators
      COMPARISON_OPERATORS = {
        gt: "$gt",
        gte: "$gte",
        lt: "$lt",
        lte: "$lte",
        ne: "$ne",
        eq: "$eq",
      }.freeze

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        value = formatted_value
        field_name = Parse::Query.format_field(@operation.operand)
        size_expr = { "$size" => { "$ifNull" => ["$#{field_name}", []] } }

        if value.is_a?(Integer)
          # Simple exact match
          raise ArgumentError, "#{self.class}: Size value must be non-negative" if value < 0

          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [size_expr, value],
                },
              },
            },
          ]
        elsif value.is_a?(Hash)
          # Hash with comparison operators
          conditions = []

          value.each do |op, val|
            op_sym = op.to_sym
            unless COMPARISON_OPERATORS.key?(op_sym)
              raise ArgumentError, "#{self.class}: Unknown operator '#{op}'. Valid operators: #{COMPARISON_OPERATORS.keys.join(", ")}"
            end
            unless val.is_a?(Integer) && val >= 0
              raise ArgumentError, "#{self.class}: Value for '#{op}' must be a non-negative integer"
            end

            mongo_op = COMPARISON_OPERATORS[op_sym]
            conditions << { mongo_op => [size_expr, val] }
          end

          # Combine multiple conditions with $and
          expr = conditions.length == 1 ? conditions.first : { "$and" => conditions }

          pipeline = [
            {
              "$match" => {
                "$expr" => expr,
              },
            },
          ]
        else
          raise ArgumentError, "#{self.class}: Value must be an integer or hash with comparison operators (gt, gte, lt, lte, ne, eq)"
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Array empty constraint - matches arrays with no elements.
    # Uses direct equality for the true case (index-friendly) rather than $size.
    #
    #  q.where :tags.arr_empty => true   # arrays with 0 elements (uses { field: [] })
    #  q.where :tags.arr_empty => false  # arrays with 1+ elements (uses $size > 0)
    #
    # @note This uses the arr_empty name to avoid conflict with the existing empty constraint
    #   which checks if the first array element exists.
    # @note The true case uses equality which can leverage MongoDB indexes.
    #   The false case still requires $size which cannot use indexes.
    #
    # @see ArraySizeConstraint
    # @see ArrayNotEmptyConstraint
    # @see ArrayEmptyOrNilConstraint
    class ArrayEmptyConstraint < Constraint
      # @!method arr_empty
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.arr_empty => true
      # @return [ArrayEmptyConstraint]
      register :arr_empty

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        value = formatted_value
        unless value == true || value == false
          raise ArgumentError, "#{self.class}: Value must be true or false"
        end

        field_name = Parse::Query.format_field(@operation.operand)

        if value
          # Use direct equality for empty array (can use MongoDB index)
          pipeline = [{ "$match" => { field_name => [] } }]
        else
          # For non-empty, use $ne [] which is index-friendly
          # Note: This matches arrays with elements but also matches nil/missing
          # Use not_empty constraint if you need to exclude nil/missing
          pipeline = [{ "$match" => { field_name => { "$ne" => [] } } }]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Array not-empty constraint - shorthand for size > 0.
    # Matches arrays that have at least one element.
    #
    #  q.where :tags.arr_nempty => true   # arrays with 1+ elements
    #  q.where :tags.arr_nempty => false  # arrays with 0 elements (same as empty)
    #
    # @see ArraySizeConstraint
    # @see ArrayEmptyConstraint
    class ArrayNotEmptyConstraint < Constraint
      # @!method arr_nempty
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.arr_nempty => true
      # @return [ArrayNotEmptyConstraint]
      register :arr_nempty

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        value = formatted_value
        unless value == true || value == false
          raise ArgumentError, "#{self.class}: Value must be true or false"
        end

        field_name = Parse::Query.format_field(@operation.operand)
        size_expr = { "$size" => { "$ifNull" => ["$#{field_name}", []] } }

        # If true, match size > 0; if false, match size == 0
        comparison = value ? { "$gt" => [size_expr, 0] } : { "$eq" => [size_expr, 0] }

        pipeline = [
          {
            "$match" => {
              "$expr" => comparison,
            },
          },
        ]

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Array empty or nil constraint - matches arrays that are empty OR nil/missing.
    # This is useful for finding records where an array field has no values,
    # whether it's explicitly empty or was never set.
    #
    #  q.where :tags.empty_or_nil => true   # matches [] or nil/missing
    #  q.where :tags.empty_or_nil => false  # matches non-empty arrays only
    #
    # @note Uses index-friendly operations where possible.
    #
    # @see ArrayEmptyConstraint
    # @see ExistsConstraint
    class ArrayEmptyOrNilConstraint < Constraint
      # @!method empty_or_nil
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.empty_or_nil => true
      # @return [ArrayEmptyOrNilConstraint]
      register :empty_or_nil

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        value = formatted_value
        unless value == true || value == false
          raise ArgumentError, "#{self.class}: Value must be true or false"
        end

        # Use formatted field name for proper Parse field mapping
        field_name = Parse::Query.format_field(@operation.operand)

        if value
          # Match empty array OR nil/missing field
          # Use explicit $eq for empty array check (more reliable through Parse Server)
          pipeline = [
            {
              "$match" => {
                "$or" => [
                  { field_name => { "$exists" => true, "$eq" => [] } },
                  { field_name => { "$exists" => false } },
                  { field_name => { "$eq" => nil } },
                ],
              },
            },
          ]
        else
          # Match non-empty arrays (must exist, not nil, and not empty)
          # Use $and to combine multiple conditions without duplicate keys
          pipeline = [
            {
              "$match" => {
                "$and" => [
                  { field_name => { "$exists" => true } },
                  { field_name => { "$ne" => nil } },
                  { field_name => { "$ne" => [] } },
                ],
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Array not empty constraint - matches arrays that have at least one element.
    # This is the opposite of empty_or_nil: it matches only non-empty arrays.
    #
    #  q.where :tags.not_empty => true   # matches non-empty arrays only
    #  q.where :tags.not_empty => false  # matches [] or nil/missing
    #
    # @note Uses index-friendly operations where possible.
    #
    # @see ArrayEmptyOrNilConstraint
    # @see ArrayEmptyConstraint
    class ArrayNotEmptyOrNilConstraint < Constraint
      # @!method not_empty
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.not_empty => true
      # @return [ArrayNotEmptyOrNilConstraint]
      register :not_empty

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        value = formatted_value
        unless value == true || value == false
          raise ArgumentError, "#{self.class}: Value must be true or false"
        end

        # Use formatted field name for proper Parse field mapping
        field_name = Parse::Query.format_field(@operation.operand)

        if value
          # Match non-empty arrays (must exist, not nil, and not empty)
          # Use $and to combine multiple conditions without duplicate keys
          pipeline = [
            {
              "$match" => {
                "$and" => [
                  { field_name => { "$exists" => true } },
                  { field_name => { "$ne" => nil } },
                  { field_name => { "$ne" => [] } },
                ],
              },
            },
          ]
        else
          # Match empty array OR nil/missing field
          # Use explicit $eq for empty array check (more reliable through Parse Server)
          pipeline = [
            {
              "$match" => {
                "$or" => [
                  { field_name => { "$exists" => true, "$eq" => [] } },
                  { field_name => { "$exists" => false } },
                  { field_name => { "$eq" => nil } },
                ],
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Set equality constraint using MongoDB aggregation with $setEquals.
    # Matches arrays that contain exactly the same elements, regardless of order.
    # This is order-independent matching: [A, B] matches [B, A] but not [A, B, C].
    #
    #  q.where :field.set_equals => ["rock", "pop"]
    #  q.where :tags.set_equals => [category1, category2]  # for pointers
    #
    # For pointer arrays (has_many relations), pass Parse objects or pointers.
    # The constraint will automatically extract objectIds for comparison.
    #
    # @note This constraint uses aggregation pipeline with MongoDB $setEquals.
    #
    # @see ContainsAllConstraint
    # @see ArrayEqConstraint
    class ArraySetEqualsConstraint < Constraint
      # @!method set_equals
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.set_equals => ["value1", "value2"]
      #  q.where :categories.set_equals => [cat1, cat2]
      # @return [ArraySetEqualsConstraint]
      register :set_equals

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        val = list_value

        field_name = Parse::Query.format_field(@operation.operand)

        # Check if values are pointers (Parse objects or pointer objects)
        is_pointer_array = val.any? do |item|
          item.respond_to?(:pointer) || item.is_a?(Parse::Pointer)
        end

        if is_pointer_array
          # Extract objectIds from pointers for comparison
          target_ids = val.map do |item|
            if item.respond_to?(:id)
              item.id
            elsif item.is_a?(Parse::Pointer)
              item.id
            else
              item
            end
          end

          # Validate all IDs are present (unsaved objects have nil IDs)
          if target_ids.any?(&:nil?)
            raise ArgumentError, "#{self.class.name}: Cannot use unsaved objects (missing ID) in array constraint"
          end

          # For pointer arrays, we need to map the objectIds from the stored pointers.
          # $ifNull coerces a missing/null field to [] so $map (and $setEquals) don't
          # raise type errors on legacy documents that lack the field.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$setEquals" => [
                    { "$map" => {
                      "input" => { "$ifNull" => ["$#{field_name}", []] },
                      "as" => "p",
                      "in" => "$$p.objectId",
                    } },
                    target_ids,
                  ],
                },
              },
            },
          ]
        else
          # For simple value arrays (strings, numbers, etc.).
          # $ifNull coerces a missing/null field to [] so $setEquals doesn't raise
          # a type error on legacy documents that lack the field.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$setEquals" => [
                    { "$ifNull" => ["$#{field_name}", []] },
                    val,
                  ],
                },
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Exact array equality constraint using MongoDB aggregation with $eq.
    # Matches arrays that are exactly equal, including element order.
    # This is order-dependent matching: [A, B] does NOT match [B, A].
    #
    #  q.where :field.eq_array => ["rock", "pop"]
    #  q.where :tags.eq_array => [category1, category2]  # for pointers
    #
    # For pointer arrays (has_many relations), pass Parse objects or pointers.
    # The constraint will automatically extract objectIds for comparison.
    #
    # @note This constraint uses aggregation pipeline with MongoDB $eq on arrays.
    #
    # @see ContainsAllConstraint
    # @see ArraySetEqualsConstraint
    class ArrayEqConstraint < Constraint
      # @!method eq_array
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.eq_array => ["value1", "value2"]
      #  q.where :categories.eq_array => [cat1, cat2]
      # @return [ArrayEqConstraint]
      #
      # @note Use :eq_array for explicit array equality matching.
      #   Simple :eq is handled by the base Constraint class for scalar equality.
      register :eq_array

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        val = list_value

        field_name = Parse::Query.format_field(@operation.operand)

        # Check if values are pointers (Parse objects or pointer objects)
        is_pointer_array = val.any? do |item|
          item.respond_to?(:pointer) || item.is_a?(Parse::Pointer)
        end

        if is_pointer_array
          # Extract objectIds from pointers for comparison
          target_ids = val.map do |item|
            if item.respond_to?(:id)
              item.id
            elsif item.is_a?(Parse::Pointer)
              item.id
            else
              item
            end
          end

          # Validate all IDs are present (unsaved objects have nil IDs)
          if target_ids.any?(&:nil?)
            raise ArgumentError, "#{self.class.name}: Cannot use unsaved objects (missing ID) in array constraint"
          end

          # For pointer arrays, compare mapped objectIds with exact equality (order matters).
          # $ifNull coerces a missing/null field to [] so $map doesn't raise a type
          # error on legacy documents that lack the field.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [
                    { "$map" => {
                      "input" => { "$ifNull" => ["$#{field_name}", []] },
                      "as" => "p",
                      "in" => "$$p.objectId",
                    } },
                    target_ids,
                  ],
                },
              },
            },
          ]
        else
          # For simple value arrays, direct $eq comparison (order matters).
          # $ifNull coerces a missing/null field to [] so a doc lacking the field
          # is treated the same as one with [], consistent with set_equals/arr_empty.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [
                    { "$ifNull" => ["$#{field_name}", []] },
                    val,
                  ],
                },
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Array not-equal constraint using MongoDB aggregation with $ne.
    # Matches arrays that are NOT exactly equal (including element order).
    # This is order-dependent: [A, B] does NOT match [A, B] but DOES match [B, A].
    #
    #  q.where :field.neq => ["rock", "pop"]
    #  q.where :tags.neq => [category1, category2]  # for pointers
    #
    # @note This constraint uses aggregation pipeline with MongoDB $ne on arrays.
    #
    # @see ArrayEqConstraint
    # @see ArrayNotSetEqualsConstraint
    class ArrayNeqConstraint < Constraint
      # @!method neq
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.neq => ["value1", "value2"]
      #  q.where :categories.neq => [cat1, cat2]
      # @return [ArrayNeqConstraint]
      register :neq

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        val = list_value

        field_name = Parse::Query.format_field(@operation.operand)

        # Check if values are pointers (Parse objects or pointer objects)
        is_pointer_array = val.any? do |item|
          item.respond_to?(:pointer) || item.is_a?(Parse::Pointer)
        end

        if is_pointer_array
          # Extract objectIds from pointers for comparison
          target_ids = val.map do |item|
            if item.respond_to?(:id)
              item.id
            elsif item.is_a?(Parse::Pointer)
              item.id
            else
              item
            end
          end

          # Validate all IDs are present (unsaved objects have nil IDs)
          if target_ids.any?(&:nil?)
            raise ArgumentError, "#{self.class.name}: Cannot use unsaved objects (missing ID) in array constraint"
          end

          # For pointer arrays, compare mapped objectIds with $ne (order matters).
          # $ifNull coerces a missing/null field to [] so $map doesn't raise a type
          # error on legacy documents that lack the field.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$ne" => [
                    { "$map" => {
                      "input" => { "$ifNull" => ["$#{field_name}", []] },
                      "as" => "p",
                      "in" => "$$p.objectId",
                    } },
                    target_ids,
                  ],
                },
              },
            },
          ]
        else
          # For simple value arrays, direct $ne comparison (order matters).
          # $ifNull coerces a missing/null field to [] so a doc lacking the field
          # is treated the same as one with [], consistent with set_equals/arr_empty.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$ne" => [
                    { "$ifNull" => ["$#{field_name}", []] },
                    val,
                  ],
                },
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Not-set-equals constraint using MongoDB aggregation with $not and $setEquals.
    # Matches arrays that do NOT contain exactly the same elements (regardless of order).
    # This is order-independent: [A, B, C] does NOT match [A, B] but [C, B, A] DOES match.
    #
    #  q.where :field.not_set_equals => ["rock", "pop"]
    #  q.where :tags.not_set_equals => [category1, category2]  # for pointers
    #
    # @note This constraint uses aggregation pipeline with MongoDB $not and $setEquals.
    #
    # @see ArraySetEqualsConstraint
    # @see ArrayNeqConstraint
    class ArrayNotSetEqualsConstraint < Constraint
      # @!method not_set_equals
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.not_set_equals => ["value1", "value2"]
      #  q.where :categories.not_set_equals => [cat1, cat2]
      # @return [ArrayNotSetEqualsConstraint]
      register :not_set_equals

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        val = list_value

        field_name = Parse::Query.format_field(@operation.operand)

        # Check if values are pointers (Parse objects or pointer objects)
        is_pointer_array = val.any? do |item|
          item.respond_to?(:pointer) || item.is_a?(Parse::Pointer)
        end

        if is_pointer_array
          # Extract objectIds from pointers for comparison
          target_ids = val.map do |item|
            if item.respond_to?(:id)
              item.id
            elsif item.is_a?(Parse::Pointer)
              item.id
            else
              item
            end
          end

          # Validate all IDs are present (unsaved objects have nil IDs)
          if target_ids.any?(&:nil?)
            raise ArgumentError, "#{self.class.name}: Cannot use unsaved objects (missing ID) in array constraint"
          end

          # For pointer arrays, use $not with $setEquals on mapped objectIds.
          # $ifNull coerces a missing/null field to [] so $map doesn't raise a type
          # error on legacy documents that lack the field. A missing field is
          # treated the same as [] for set-equality purposes.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$not" => {
                    "$setEquals" => [
                      { "$map" => {
                        "input" => { "$ifNull" => ["$#{field_name}", []] },
                        "as" => "p",
                        "in" => "$$p.objectId",
                      } },
                      target_ids,
                    ],
                  },
                },
              },
            },
          ]
        else
          # For simple value arrays, use $not with $setEquals.
          # $ifNull coerces a missing/null field to [] so $setEquals doesn't raise
          # a type error on legacy documents that lack the field.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$not" => {
                    "$setEquals" => [
                      { "$ifNull" => ["$#{field_name}", []] },
                      val,
                    ],
                  },
                },
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Element match constraint for arrays of objects.
    # Matches documents where at least one array element matches all specified criteria.
    #
    #  # Find posts where comments array has an approved comment by the user
    #  q.where :comments.elem_match => { author: user, approved: true }
    #
    #  # Find items where tags array has a tag with specific properties
    #  q.where :tags.elem_match => { name: "featured", priority: { "$gt" => 5 } }
    #
    # @note While $elemMatch is a standard MongoDB query operator, Parse Server's
    #   REST API query endpoint does not support it directly (returns "bad constraint").
    #   This constraint uses aggregation pipeline to work around this limitation.
    #   Aggregation is efficient for complex multi-field element matching that would
    #   otherwise require multiple queries or client-side filtering.
    #
    # @see ContainsAllConstraint
    class ArrayElemMatchConstraint < Constraint
      # @!method elem_match
      # A registered method on a symbol to create the constraint.
      # Uses aggregation pipeline since Parse Server doesn't support $elemMatch in queries.
      # @example
      #  q.where :comments.elem_match => { author: user, approved: true }
      # @return [ArrayElemMatchConstraint]
      register :elem_match

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        val = formatted_value
        unless val.is_a?(Hash)
          raise ArgumentError, "#{self.class}: Value must be a hash of criteria for element matching"
        end

        field_name = Parse::Query.format_field(@operation.operand)

        # Convert any Parse objects to pointers in the criteria
        converted_val = convert_criteria(val)

        # Build the aggregation pipeline with $elemMatch
        # Parse Server doesn't support $elemMatch as a native query constraint,
        # but it works within aggregation pipeline $match stages
        pipeline = [
          {
            "$match" => {
              field_name => {
                "$elemMatch" => converted_val,
              },
            },
          },
        ]

        { "__aggregation_pipeline" => pipeline }
      end

      private

      def convert_criteria(criteria)
        criteria.transform_values do |v|
          if v.respond_to?(:pointer)
            v.pointer
          elsif v.is_a?(Hash)
            convert_criteria(v)
          else
            v
          end
        end
      end
    end

    # Subset constraint - array only contains elements from the given set.
    # Uses MongoDB aggregation with $setIsSubset.
    #
    #  # Find items where tags only contain elements from the allowed list
    #  q.where :tags.subset_of => ["rock", "pop", "jazz"]
    #
    #  # This will match:
    #  #   ["rock"] - yes (subset)
    #  #   ["rock", "pop"] - yes (subset)
    #  #   ["rock", "classical"] - no ("classical" not in allowed set)
    #
    # @note This constraint uses MongoDB aggregation pipeline with $setIsSubset.
    #   While $expr expressions cannot utilize field indexes, aggregation enables
    #   set operations not available in standard Parse queries.
    #
    # @see ContainsAllConstraint
    class ArraySubsetOfConstraint < Constraint
      # @!method subset_of
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :tags.subset_of => ["rock", "pop", "jazz"]
      # @return [ArraySubsetOfConstraint]
      register :subset_of

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        val = list_value

        field_name = Parse::Query.format_field(@operation.operand)

        # Check if values are pointers
        is_pointer_array = val.any? do |item|
          item.respond_to?(:pointer) || item.is_a?(Parse::Pointer)
        end

        if is_pointer_array
          # Extract objectIds from pointers
          target_ids = val.map do |item|
            if item.respond_to?(:id)
              item.id
            elsif item.is_a?(Parse::Pointer)
              item.id
            else
              item
            end
          end

          # Validate all IDs are present (unsaved objects have nil IDs)
          if target_ids.any?(&:nil?)
            raise ArgumentError, "#{self.class.name}: Cannot use unsaved objects (missing ID) in array constraint"
          end

          # $ifNull coerces a missing/null field to [] so $map (and $setIsSubset)
          # don't raise type errors on legacy documents that lack the field.
          # The empty set is a subset of every set, so a missing field matches
          # any subset_of target — consistent with treating missing as [].
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$setIsSubset" => [
                    { "$map" => {
                      "input" => { "$ifNull" => ["$#{field_name}", []] },
                      "as" => "p",
                      "in" => "$$p.objectId",
                    } },
                    target_ids,
                  ],
                },
              },
            },
          ]
        else
          # $ifNull coerces a missing/null field to [] so $setIsSubset doesn't
          # raise a type error on legacy documents that lack the field.
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$setIsSubset" => [
                    { "$ifNull" => ["$#{field_name}", []] },
                    val,
                  ],
                },
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # First element constraint - match based on the first element of an array.
    # Uses MongoDB aggregation with $arrayElemAt.
    #
    #  q.where :tags.first => "rock"  # first element equals "rock"
    #
    # @note This constraint uses MongoDB aggregation pipeline with $arrayElemAt.
    #   While $expr expressions cannot utilize field indexes, aggregation enables
    #   positional array access not available in standard Parse queries.
    #
    # @see ArrayLastConstraint
    class ArrayFirstConstraint < Constraint
      # @!method first
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :tags.first => "rock"
      # @return [ArrayFirstConstraint]
      register :first

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        val = formatted_value
        field_name = Parse::Query.format_field(@operation.operand)

        # Handle pointer values. Wrap field reference in $ifNull so a missing
        # field is treated as [] (yielding null from $arrayElemAt) rather than
        # propagating a Missing value through the pipeline.
        if val.respond_to?(:id)
          compare_val = val.id
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [
                    { "$arrayElemAt" => [{ "$map" => {
                      "input" => { "$ifNull" => ["$#{field_name}", []] },
                      "as" => "p",
                      "in" => "$$p.objectId",
                    } }, 0] },
                    compare_val,
                  ],
                },
              },
            },
          ]
        elsif val.is_a?(Parse::Pointer)
          compare_val = val.id
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [
                    { "$arrayElemAt" => [{ "$map" => {
                      "input" => { "$ifNull" => ["$#{field_name}", []] },
                      "as" => "p",
                      "in" => "$$p.objectId",
                    } }, 0] },
                    compare_val,
                  ],
                },
              },
            },
          ]
        else
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [
                    { "$arrayElemAt" => [{ "$ifNull" => ["$#{field_name}", []] }, 0] },
                    val,
                  ],
                },
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Last element constraint - match based on the last element of an array.
    # Uses MongoDB aggregation with $arrayElemAt and index -1.
    #
    #  q.where :tags.last => "pop"  # last element equals "pop"
    #
    # @note This constraint uses MongoDB aggregation pipeline with $arrayElemAt.
    #   While $expr expressions cannot utilize field indexes, aggregation enables
    #   positional array access not available in standard Parse queries.
    #
    # @see ArrayFirstConstraint
    class ArrayLastConstraint < Constraint
      # @!method last
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :tags.last => "pop"
      # @return [ArrayLastConstraint]
      register :last

      # @return [Hash] the compiled constraint using aggregation pipeline.
      def build
        val = formatted_value
        field_name = Parse::Query.format_field(@operation.operand)

        # Handle pointer values. Wrap field reference in $ifNull so a missing
        # field is treated as [] (yielding null from $arrayElemAt) rather than
        # propagating a Missing value through the pipeline.
        if val.respond_to?(:id)
          compare_val = val.id
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [
                    { "$arrayElemAt" => [{ "$map" => {
                      "input" => { "$ifNull" => ["$#{field_name}", []] },
                      "as" => "p",
                      "in" => "$$p.objectId",
                    } }, -1] },
                    compare_val,
                  ],
                },
              },
            },
          ]
        elsif val.is_a?(Parse::Pointer)
          compare_val = val.id
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [
                    { "$arrayElemAt" => [{ "$map" => {
                      "input" => { "$ifNull" => ["$#{field_name}", []] },
                      "as" => "p",
                      "in" => "$$p.objectId",
                    } }, -1] },
                    compare_val,
                  ],
                },
              },
            },
          ]
        else
          pipeline = [
            {
              "$match" => {
                "$expr" => {
                  "$eq" => [
                    { "$arrayElemAt" => [{ "$ifNull" => ["$#{field_name}", []] }, -1] },
                    val,
                  ],
                },
              },
            },
          ]
        end

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Equivalent to the `$select` Parse query operation. This matches a value for a
    # key in the result of a different query.
    #  q.where :field.select => { key: "field", query: query }
    #
    #  # example
    #  value = { key: 'city', query: Artist.where(:fan_count.gt => 50) }
    #  q.where :hometown.select => value
    #
    #  # if the local field is the same name as the foreign table field, you can omit hash
    #  # assumes key: 'city'
    #  q.where :city.select => Artist.where(:fan_count.gt => 50)
    #
    class SelectionConstraint < Constraint
      # @!method select
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$select".
      # @return [SelectionConstraint]
      constraint_keyword :$select
      register :select

      # @return [Hash] the compiled constraint.
      def build

        # if it's a hash, then it should be {:key=>"objectId", :query=>[]}
        remote_field_name = @operation.operand
        if @value.is_a?(Hash)
          res = @value.symbolize_keys
          remote_field_name = res[:key] || remote_field_name
          query = res[:query]
          unless query.is_a?(Parse::Query)
            raise ArgumentError, "Invalid Parse::Query object provided in :query field of value: #{@operation.operand}.#{$dontSelect} => #{@value}"
          end
          query = query.compile_subquery
        elsif @value.is_a?(Parse::Query)
          # if its a query, then assume dontSelect key is the same name as operand.
          query = @value.compile_subquery
        else
          raise ArgumentError, "Invalid `:select` query constraint. It should follow the format: :field.select => { key: 'key', query: '<Parse::Query>' }"
        end
        { @operation.operand => { :$select => { key: remote_field_name, query: query } } }
      end
    end

    # Equivalent to the `$dontSelect` Parse query operation. Requires that a field's
    # value not match a value for a key in the result of a different query.
    #
    #  q.where :field.reject => { key: :other_field, query: query }
    #
    #  value = { key: 'city', query: Artist.where(:fan_count.gt => 50) }
    #  q.where :hometown.reject => value
    #
    #  # if the local field is the same name as the foreign table field, you can omit hash
    #  # assumes key: 'city'
    #  q.where :city.reject => Artist.where(:fan_count.gt => 50)
    #
    # @see SelectionConstraint
    class RejectionConstraint < Constraint

      # @!method dont_select
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$dontSelect".
      # @example
      #  q.where :field.reject => { key: :other_field, query: query }
      # @return [RejectionConstraint]

      # @!method reject
      # Alias for {dont_select}
      # @return [RejectionConstraint]
      constraint_keyword :$dontSelect
      register :reject
      register :dont_select

      # @return [Hash] the compiled constraint.
      def build

        # if it's a hash, then it should be {:key=>"objectId", :query=>[]}
        remote_field_name = @operation.operand
        if @value.is_a?(Hash)
          res = @value.symbolize_keys
          remote_field_name = res[:key] || remote_field_name
          query = res[:query]
          unless query.is_a?(Parse::Query)
            raise ArgumentError, "Invalid Parse::Query object provided in :query field of value: #{@operation.operand}.#{$dontSelect} => #{@value}"
          end
          query = query.compile_subquery
        elsif @value.is_a?(Parse::Query)
          # if its a query, then assume dontSelect key is the same name as operand.
          query = @value.compile_subquery
        else
          raise ArgumentError, "Invalid `:reject` query constraint. It should follow the format: :field.reject => { key: 'key', query: '<Parse::Query>' }"
        end
        { @operation.operand => { :$dontSelect => { key: remote_field_name, query: query } } }
      end
    end

    # Equivalent to the `$regex` Parse query operation. Requires that a field value
    # match a regular expression.
    #
    #  q.where :field.like => /ruby_regex/i
    #  :name.like => /Bob/i
    #
    #  # Opt into Unicode-aware matching (Parse Server 8.3.0+ over REST,
    #  # MongoDB 6.1+ mongo-direct). The hash form compiles to the explicit
    #  # $regex/$options shape and adds the `u` flag:
    #  q.where :name.like => { value: /café/i, unicode: true }
    #  # Generates: "name": { "$regex": "café", "$options": "iu" }
    #
    class RegularExpressionConstraint < Constraint
      # Requires that a key's value match a regular expression.
      # Includes security validation to prevent ReDoS attacks.

      # @!method like
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$regex".
      # @example
      #  q.where :field.like => /ruby_regex/i
      # @return [RegularExpressionConstraint]

      # @!method regex
      # Alias for {like}
      # @return [RegularExpressionConstraint]
      constraint_keyword :$regex
      register :like
      register :regex

      # Builds the regex constraint with security validation.
      # @raise [ArgumentError] if the pattern is potentially dangerous (ReDoS)
      # @return [Hash] the compiled constraint
      def build
        # Opt-in `{ value:, unicode: true }` form. Unlike the bare form (which
        # stringifies a Ruby Regexp to its inline-flag source, e.g.
        # "(?i-mx:Bob)"), this compiles to the explicit $regex/$options shape so
        # the `u` flag can be appended for Unicode-aware matching.
        if @value.is_a?(Hash)
          raw, unicode = regex_unicode_option(@value)
          pattern_str = raw.is_a?(Regexp) ? raw.source : raw.to_s
          options = +""
          options << "i" if raw.is_a?(Regexp) && raw.casefold?
          options << "u" if unicode

          Parse::RegexSecurity.validate!(pattern_str)

          return options.empty? ?
                   { @operation.operand => { key => pattern_str } } :
                   { @operation.operand => { key => pattern_str, :$options => options } }
        end

        value = formatted_value
        pattern_str = value.is_a?(Regexp) ? value.source : value.to_s
        options = value.is_a?(Regexp) && value.casefold? ? "i" : nil

        # Validate the regex pattern for ReDoS vulnerabilities
        Parse::RegexSecurity.validate!(pattern_str)

        if options
          { @operation.operand => { key => pattern_str, :$options => options } }
        else
          { @operation.operand => { key => pattern_str } }
        end
      end
    end

    # Equivalent to the `$relatedTo` Parse query operation. If you want to
    # retrieve objects that are members of a `Relation` field in your Parse class.
    #
    #  q.where :field.related_to => pointer
    #
    #  # find all Users who have liked this post object
    #  post = Post.first
    #  users = Parse::User.all :likes.related_to => post
    #
    class RelationQueryConstraint < Constraint
      # @!method related_to
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$relatedTo".
      # @example
      #   q.where :field.related_to => pointer
      # @return [RelationQueryConstraint]

      # @!method rel
      # Alias for {related_to}
      # @return [RelationQueryConstraint]
      constraint_keyword :$relatedTo
      register :related_to
      register :rel

      # @return [Hash] the compiled constraint.
      def build
        # pointer = formatted_value
        # unless pointer.is_a?(Parse::Pointer)
        #   raise "Invalid Parse::Pointer passed to :related(#{@operation.operand}) constraint : #{pointer}"
        # end
        { :$relatedTo => { object: formatted_value, key: @operation.operand } }
      end
    end

    # Equivalent to the `$inQuery` Parse query operation. Useful if you want to
    # retrieve objects where a field contains an object that matches another query.
    #
    #  q.where :field.matches => query
    #  # assume Post class has an image column.
    #  q.where :post.matches => Post.where(:image.exists => true )
    #
    class InQueryConstraint < Constraint
      # @!method matches
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$inQuery".
      # @example
      #  q.where :field.matches => query
      # @return [InQueryConstraint]

      # @!method in_query
      # Alias for {matches}
      # @return [InQueryConstraint]
      constraint_keyword :$inQuery
      register :matches
      register :in_query
    end

    # Equivalent to the `$notInQuery` Parse query operation. Useful if you want to
    # retrieve objects where a field contains an object that does not match another query.
    # This is the inverse of the {InQueryConstraint}.
    #
    #  q.where :field.excludes => query
    #
    #  q.where :post.excludes => Post.where(:image.exists => true
    #
    class NotInQueryConstraint < Constraint
      # @!method excludes
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$notInQuery".
      # @example
      #   q.where :field.excludes => query
      # @return [NotInQueryConstraint]

      # @!method not_in_query
      # Alias for {excludes}
      # @return [NotInQueryConstraint]
      constraint_keyword :$notInQuery
      register :excludes
      register :not_in_query
    end

    # Equivalent to the `$nearSphere` Parse query operation. This is only applicable
    # if the field is of type `GeoPoint`. This will query Parse and return a list of
    # results ordered by distance with the nearest object being first.
    #
    #  q.where :field.near => geopoint
    #
    #  geopoint = Parse::GeoPoint.new(30.0, -20.0)
    #  PlaceObject.all :location.near => geopoint
    # If you wish to constrain the geospatial query to a maximum number of _miles_,
    # you can utilize the `max_miles` method on a `Parse::GeoPoint` object. This
    # is equivalent to the `$maxDistanceInMiles` constraint used with `$nearSphere`.
    #
    #  q.where :field.near => geopoint.max_miles(distance)
    #  # or provide a triplet includes max miles constraint
    #  q.where :field.near => [lat, lng, miles]
    #
    #  geopoint = Parse::GeoPoint.new(30.0, -20.0)
    #  PlaceObject.all :location.near => geopoint.max_miles(10)
    #
    # @todo Add support $maxDistanceInKilometers (for kms) and $maxDistanceInRadians (for radian angle).
    class NearSphereQueryConstraint < Constraint
      # @!method near
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$nearSphere".
      # @example
      #  q.where :field.near => geopoint
      #  q.where :field.near => geopoint.max_miles(distance)
      #  q.where :field.near => geopoint.max_kilometers(distance)
      # @return [NearSphereQueryConstraint]
      constraint_keyword :$nearSphere
      register :near

      # Conversion factors mirror WithinSphereQueryConstraint so the cap
      # below is unit-agnostic.
      KM_PER_RADIAN = 6371.0
      MILES_PER_RADIAN = 3958.8
      # Whole-sphere cap (π radians ≈ 6371π km ≈ 3958.8π miles). A
      # `$nearSphere` with a larger `$maxDistanceIn*` defeats the
      # `2dsphere` early-termination optimization and degenerates to a
      # full geo scan.
      MAX_RADIANS = Math::PI

      # @return [Hash] the compiled constraint.
      def build
        point = formatted_value
        max_distance = nil
        unit = :miles
        if point.is_a?(Array) && point.count > 1
          if point.count >= 3
            max_distance = point[2]
            # max_kilometers / max_radians tag the array with their unit
            # symbol in the 4th slot so we can dispatch to the right
            # Parse operator key. max_miles leaves slot 3 nil and the
            # default :miles applies.
            unit = point[3] if [:km, :radians].include?(point[3])
          end
          point = { __type: "GeoPoint", latitude: point[0], longitude: point[1] }
        end
        if max_distance.present? && max_distance > 0
          # Cap radius at whole-sphere coverage (π radians) regardless
          # of the chosen unit. Without this cap, an attacker-controlled
          # `max_*` (e.g. user-supplied km) can submit a huge value and
          # force a full-collection scan.
          radians_for_check = case unit
            when :km then max_distance.to_f / KM_PER_RADIAN
            when :radians then max_distance.to_f
            else max_distance.to_f / MILES_PER_RADIAN
            end
          if radians_for_check > MAX_RADIANS
            raise ArgumentError, "[Parse::Query] `near` max distance #{max_distance} #{unit} " \
                                 "(#{radians_for_check} radians) exceeds whole-sphere coverage " \
                                 "(π radians). A radius that large defeats the 2dsphere index " \
                                 "and degenerates $nearSphere into a full collection scan."
          end

          distance_key = case unit
            when :km then :$maxDistanceInKilometers
            when :radians then :$maxDistance
            else :$maxDistanceInMiles
            end
          return { @operation.operand => { key => point, distance_key => max_distance.to_f } }
        end
        { @operation.operand => { key => point } }
      end
    end

    # Equivalent to the `$within` Parse query operation and `$box` geopoint
    # constraint. The rectangular bounding box is defined by a southwest point as
    # the first parameter, followed by the a northeast point. Please note that Geo
    # box queries that cross the international date lines are not currently
    # supported by Parse.
    #
    #  q.where :field.within_box => [soutwestGeoPoint, northeastGeoPoint]
    #
    #  sw = Parse::GeoPoint.new 32.82, -117.23 # San Diego
    #  ne = Parse::GeoPoint.new 36.12, -115.31 # Las Vegas
    #
    #  # get all PlaceObjects inside this bounding box
    #  PlaceObject.all :location.within_box => [sw,ne]
    #
    class WithinGeoBoxQueryConstraint < Constraint
      # @!method within_box
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$within".
      # @example
      #  q.where :field.within_box => [soutwestGeoPoint, northeastGeoPoint]
      # @return [WithinGeoBoxQueryConstraint]
      constraint_keyword :$within
      register :within_box

      # @return [Hash] the compiled constraint.
      def build
        geopoint_values = formatted_value
        unless geopoint_values.is_a?(Array) && geopoint_values.count == 2 &&
               geopoint_values.first.is_a?(Parse::GeoPoint) && geopoint_values.last.is_a?(Parse::GeoPoint)
          raise(ArgumentError, "[Parse::Query] Invalid query value parameter passed to `within_box` constraint. " +
                               "Values in array must be `Parse::GeoPoint` objects and " +
                               "it should be in an array format: [southwestPoint, northeastPoint]")
        end
        { @operation.operand => { :$within => { :$box => geopoint_values } } }
      end
    end

    # Equivalent to the `$geoWithin` Parse query operation and `$polygon` geopoints
    # constraint. The polygon area is defined by a list of {Parse::GeoPoint}
    # objects that make up the enclosed area. A polygon query should have 3 or more geopoints.
    # Please note that some Geo queries that cross the international date lines are not currently
    # supported by Parse.
    #
    #  # As many points as you want, minimum 3
    #  q.where :field.within_polygon => [geopoint1, geopoint2, geopoint3]
    #
    #  # Polygon for the Bermuda Triangle
    #  bermuda  = Parse::GeoPoint.new 32.3078000,-64.7504999 # Bermuda
    #  miami    = Parse::GeoPoint.new 25.7823198,-80.2660226 # Miami, FL
    #  san_juan = Parse::GeoPoint.new 18.3848232,-66.0933608 # San Juan, PR
    #
    #  # get all sunken ships inside the Bermuda Triangle
    #  SunkenShip.all :location.within_polygon => [bermuda, san_juan, miami]
    #
    class WithinPolygonQueryConstraint < Constraint
      # @!method within_polygon
      # A registered method on a symbol to create the constraint. Maps to Parse
      # operator "$geoWithin" with "$polygon" subconstraint. Takes either an
      # array of {Parse::GeoPoint} objects (legacy form) or a {Parse::Polygon}
      # instance (preferred when the polygon is already modeled).
      # @example
      #  # As many points as you want
      #  q.where :field.within_polygon => [geopoint1, geopoint2, geopoint3]
      #
      #  # Or pass an existing Parse::Polygon directly. Parse Server accepts
      #  # the same `{__type: "Polygon", coordinates: [...]}` object form for
      #  # the `$polygon` argument as the legacy GeoPoint-array form.
      #  q.where :field.within_polygon => polygon
      # @return [WithinPolygonQueryConstraint]
      # @version 1.7.0 (requires Server v2.4.2 or later)
      constraint_keyword :$geoWithin
      register :within_polygon

      # @return [Hash] the compiled constraint.
      def build
        value = formatted_value
        if value.is_a?(Parse::Polygon)
          # Parse Server's REST `$polygon` operator expects the legacy
          # array-of-GeoPoint wire shape (each element a
          # `{__type: "GeoPoint", latitude:, longitude:}` hash). The
          # `{__type: "Polygon", coordinates: ...}` wrapper that
          # `Parse::Polygon#as_json` produces is the storage / property
          # shape, NOT a valid `$polygon` operand. If it reaches Parse
          # Server it is rejected with a 500; if it ever reached raw
          # MongoDB, `$polygon` requires `[lng, lat]` order while
          # `Parse::Polygon.coordinates` stores `[lat, lng]` — silent
          # axis swap. Convert here.
          geopoints = value.coordinates.map do |(lat, lng)|
            { __type: "GeoPoint", latitude: lat, longitude: lng }
          end
          return { @operation.operand => { :$geoWithin => { :$polygon => geopoints } } }
        end

        unless value.is_a?(Array) &&
               value.all? { |point| point.is_a?(Parse::GeoPoint) } &&
               value.count > 2
          raise ArgumentError, "[Parse::Query] Invalid query value parameter passed to" \
                " `within_polygon` constraint: Value must be a Parse::Polygon, or an array" \
                " with 3 or more `Parse::GeoPoint` objects."
        end

        { @operation.operand => { :$geoWithin => { :$polygon => value } } }
      end
    end

    # Equivalent to the `$geoWithin` Parse query operation with `$centerSphere`
    # subconstraint. Filters a {Parse::GeoPoint} column by subscription in a
    # circular region defined by a center point and a radius. Unlike
    # `:field.near => geopoint.max_*(N)`, this constraint does NOT order
    # results by distance, which makes it cheap and composable inside `$or`
    # branches and aggregation pipelines.
    #
    # The radius is in **radians** at the wire level. For convenience the DSL
    # accepts an Array tuple `[geopoint, distance, unit]` where `unit` may be
    # `:radians` (default), `:km` / `:kilometers`, or `:miles`; the SDK
    # converts to radians using mean-Earth-radius 6371 km / 3958.8 mi.
    #
    #  q.where :location.within_sphere => [center, 5, :km]
    #  q.where :location.within_sphere => [center, 10, :miles]
    #  q.where :location.within_sphere => [center, 0.001]            # radians
    #
    # @version 4.4.0 (requires Parse Server with `$centerSphere` support)
    class WithinSphereQueryConstraint < Constraint
      # @!method within_sphere
      # A registered method on a symbol to create the constraint. Maps to
      # Parse operator "$geoWithin" with "$centerSphere" subconstraint.
      # @example
      #  q.where :location.within_sphere => [center_geopoint, 5, :km]
      # @return [WithinSphereQueryConstraint]
      constraint_keyword :$geoWithin
      register :within_sphere

      KM_PER_RADIAN = 6371.0
      MILES_PER_RADIAN = 3958.8
      # Whole-sphere radius. `$centerSphere` with a radius greater than
      # π radians covers the entire sphere — a query that returns every
      # document in the collection and trivially defeats any `2dsphere`
      # index. Cap here so attacker-controlled radii (e.g. URL params
      # forwarded into the constraint) can't degenerate into a
      # full-collection scan.
      MAX_RADIANS = Math::PI

      # @return [Hash] the compiled constraint.
      def build
        value = formatted_value
        unless value.is_a?(Array) && value.length >= 2
          raise ArgumentError, "[Parse::Query] Invalid value for `within_sphere` constraint: " \
                               "expected [geopoint, distance, unit?]."
        end

        point, distance, unit = value[0], value[1], (value[2] || :radians)
        unless point.is_a?(Parse::GeoPoint)
          raise ArgumentError, "[Parse::Query] `within_sphere` first element must be a Parse::GeoPoint."
        end
        unless distance.is_a?(Numeric) && distance > 0
          raise ArgumentError, "[Parse::Query] `within_sphere` distance must be a positive number."
        end

        radians = case unit
          when :radians then distance.to_f
          when :km, :kilometers then distance.to_f / KM_PER_RADIAN
          when :miles then distance.to_f / MILES_PER_RADIAN
          else
            raise ArgumentError, "[Parse::Query] `within_sphere` unit must be :radians, :km, or :miles."
          end

        if radians > MAX_RADIANS
          raise ArgumentError, "[Parse::Query] `within_sphere` radius #{distance} #{unit} " \
                               "(#{radians} radians) exceeds whole-sphere coverage (π radians). " \
                               "A radius that large covers the entire sphere and degenerates " \
                               "$centerSphere into a full-collection scan."
        end

        # MongoDB's $centerSphere expects [longitude, latitude]
        # (GeoJSON convention), not Parse's [latitude, longitude] order.
        center = [point.longitude, point.latitude]
        # `$centerSphere` is a native MongoDB geo operator, not a
        # documented Parse Server REST find operator. Mark this
        # constraint mongo-direct-only so the query layer auto-routes
        # to {Parse::Query#results_direct}; callers without a mongo
        # connection or master-key/scoped auth will get
        # `MongoDirectRequired` rather than a silently-wrong REST
        # result.
        {
          @operation.operand => { :$geoWithin => { :$centerSphere => [center, radians] } },
          "__mongo_direct_only" => true,
        }
      end
    end

    # MongoDB-direct `$geoIntersects` with a full `$geometry` operand —
    # **NOT** a Parse Server REST operator. Returns documents whose stored
    # geometry intersects the supplied GeoJSON shape. Works against any
    # `2dsphere`-indexed column, including the `:object` columns where
    # {Parse::GeoJSON::LineString} / {Parse::GeoJSON::MultiPolygon}
    # geometries live.
    #
    # Because Parse Server's REST find layer cannot express this operator,
    # any query using `:field.geo_intersects` auto-routes through the
    # mongo-direct path (see {Parse::Query#requires_mongo_direct?}). The
    # routing gate requires `use_master_key: true` on the query AND a
    # configured {Parse::MongoDB} client — per-row ACL/CLP enforcement and
    # `beforeFind`/`afterFind` cloud triggers do not run on the
    # mongo-direct path. Use this constraint only when those concerns are
    # acceptable for the call site.
    #
    #  route = Parse::GeoJSON::LineString.new [[-122.4, 37.7], [-122.39, 37.78]]
    #  Region.query(:area.geo_intersects => route, :use_master_key => true).results
    #
    # @version 4.4.0
    class GeoIntersectsGeometryQueryConstraint < Constraint
      # @!method geo_intersects
      # A registered method on a symbol to create the constraint. Maps to
      # MongoDB's `$geoIntersects` with the `$geometry` operand. Direct-only.
      # @example
      #  q.where :area.geo_intersects => parse_geojson_geometry
      # @return [GeoIntersectsGeometryQueryConstraint]
      constraint_keyword :$geoIntersects
      register :geo_intersects

      # @return [Hash] the compiled constraint, carrying the
      #   `__mongo_direct_only` routing marker so the query layer can
      #   auto-route to {Parse::Query#results_direct}.
      def build
        geometry = coerce_to_geojson(formatted_value)
        {
          @operation.operand => {
            :$geoIntersects => { :$geometry => geometry },
          },
          "__mongo_direct_only" => true,
        }
      end

      private

      # RFC 7946 catalogue of valid GeoJSON geometry types. Allowlisting
      # here is defense-in-depth: MongoDB rejects unknown `$geometry`
      # types but a typo / attacker-controlled value should never reach
      # the wire. Forbids `$where`, `Polygon\u0000`, or any
      # non-geometry string.
      ALLOWED_GEOJSON_TYPES = %w[
        Point MultiPoint LineString MultiLineString
        Polygon MultiPolygon GeometryCollection
      ].freeze

      def coerce_to_geojson(value)
        # Ruby hash patterns only match symbol-keyed entries, so wire-shape
        # hashes (which arrive with string keys from JSON) must be normalised
        # before the inner case/in can deconstruct them.
        case value
        in Parse::GeoJSON::Geometry | Parse::Polygon | Parse::GeoPoint
          value.to_geojson
        in Hash => h
          normalised = h.respond_to?(:symbolize_keys) ? h.symbolize_keys : h
          case normalised
          in { type: String => type, coordinates: Array => coords } if ALLOWED_GEOJSON_TYPES.include?(type)
            { "type" => type, "coordinates" => coords }
          else
            raise ArgumentError, "[Parse::Query] `geo_intersects` Hash must be a GeoJSON geometry " \
                                 "with one of the RFC 7946 types " \
                                 "(#{ALLOWED_GEOJSON_TYPES.join(", ")}) and an Array of coordinates."
          end
        else
          raise ArgumentError, "[Parse::Query] `geo_intersects` expects a Parse::GeoPoint, " \
                               "Parse::Polygon, Parse::GeoJSON::Geometry, or GeoJSON Hash."
        end
      end
    end

    # Equivalent to the `$geoIntersects` Parse query operation with `$point`
    # subconstraint. This is the inverse of `within_polygon`: it queries a
    # column of type `Polygon` and returns objects whose stored polygon
    # contains the supplied {Parse::GeoPoint}. Matches `Parse.Query#polygonContains`
    # in the JS SDK.
    #
    #  q.where :area.polygon_contains => geopoint
    #
    #  pt = Parse::GeoPoint.new 25.7823, -80.2660
    #  Region.all :area.polygon_contains => pt
    #
    class PolygonContainsQueryConstraint < Constraint
      # @!method polygon_contains
      # A registered method on a symbol to create the constraint. Maps to
      # Parse operator "$geoIntersects" with "$point" subconstraint. Takes a
      # {Parse::GeoPoint} (or `[lat, lng]` array).
      # @example
      #  q.where :area.polygon_contains => geopoint
      # @return [PolygonContainsQueryConstraint]
      constraint_keyword :$geoIntersects
      register :polygon_contains

      # @return [Hash] the compiled constraint.
      def build
        value = formatted_value
        point = case value
          when Parse::GeoPoint
            { __type: "GeoPoint", latitude: value.latitude, longitude: value.longitude }
          when Array
            unless value.length == 2 && value[0].is_a?(Numeric) && value[1].is_a?(Numeric)
              raise ArgumentError, "[Parse::Query] Invalid value for `polygon_contains` constraint: " \
                                   "expected Parse::GeoPoint or [lat, lng] numeric pair."
            end
            { __type: "GeoPoint", latitude: value[0], longitude: value[1] }
          when Hash
            normalized = value.respond_to?(:symbolize_keys) ? value.symbolize_keys : value
            type = normalized[:__type] || normalized["__type"]
            lat = normalized[:latitude] || normalized[:lat]
            lng = normalized[:longitude] || normalized[:lng]
            unless type.to_s == "GeoPoint" && lat.is_a?(Numeric) && lng.is_a?(Numeric)
              raise ArgumentError, "[Parse::Query] Invalid value for `polygon_contains` constraint: " \
                                   "Hash must be the GeoPoint wire shape " \
                                   "{ __type: 'GeoPoint', latitude:, longitude: }."
            end
            { __type: "GeoPoint", latitude: lat, longitude: lng }
          else
            raise ArgumentError, "[Parse::Query] Invalid value for `polygon_contains` constraint: " \
                                 "expected Parse::GeoPoint or [lat, lng] numeric pair."
          end

        { @operation.operand => { :$geoIntersects => { :$point => point } } }
      end
    end

    # Equivalent to the full text search support with `$text` with a set of search crieteria.
    class FullTextSearchQueryConstraint < Constraint
      # @!method text_search
      # A registered method on a symbol to create the constraint. Maps to Parse
      # operator "$text" with "$search" subconstraint. Takes a hash of parameters.
      # @example
      #  # As many points as you want
      #  q.where :field.text_search => {parameters}
      #
      # Where `parameters` can be one of:
      #   $term : Specify a field to search (Required)
      #   $language : Determines the list of stop words and the rules for tokenizer.
      #   $caseSensitive : Enable or disable case sensitive search.
      #   $diacriticSensitive : Enable or disable diacritic sensitive search
      #
      # @note This method will automatically add `$` to each key of the parameters
      # hash if it doesn't already have it.
      # @return [WithinPolygonQueryConstraint]
      # @version 1.8.0 (requires Server v2.5.0 or later)
      constraint_keyword :$text
      register :text_search

      # @return [Hash] the compiled constraint.
      def build
        params = formatted_value

        params = { :$term => params.to_s } if params.is_a?(String) || params.is_a?(Symbol)

        unless params.is_a?(Hash)
          raise ArgumentError, "[Parse::Query] Invalid query value parameter passed to" \
                " `text_search` constraint: Value must be a string or a hash of parameters."
        end

        params = params.inject({}) do |h, (k, v)|
          u = k.to_s
          u = u.columnize.prepend("$") unless u.start_with?("$")
          h[u] = v
          h
        end

        unless params["$term"].present?
          raise ArgumentError, "[Parse::Query] Invalid query value parameter passed to" \
                " `text_search` constraint: Missing required `$term` subkey.\n" \
                "\tExample: #{@operation.operand}.text_search => { term: 'text to search' }"
        end

        { @operation.operand => { :$text => { :$search => params } } }
      end
    end

    # Equivalent to the `$select` Parse query operation but for key matching.
    # This matches objects where a field's value equals another field's value from a different query.
    # Useful for performing join-like operations where fields from different classes match.
    #
    #  # Find users where user.company equals customer.company
    #  customer_query = Customer.where(:active => true)
    #  user_query = User.where(:company.matches_key => { key: "company", query: customer_query })
    #
    #  # If the local field has the same name as the remote field, you can omit the key
    #  # assumes key: 'company'
    #  user_query = User.where(:company.matches_key => customer_query)
    #
    class MatchesKeyInQueryConstraint < Constraint
      # @!method matches_key_in_query
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.matches_key_in_query => { key: "remote_field", query: query }
      #  q.where :field.matches_key_in_query => query # assumes same field name
      # @return [MatchesKeyInQueryConstraint]

      # @!method matches_key
      # Alias for {matches_key_in_query}
      # @return [MatchesKeyInQueryConstraint]
      constraint_keyword :$select
      register :matches_key_in_query
      register :matches_key

      # @return [Hash] the compiled constraint.
      def build
        remote_field_name = @operation.operand

        if @value.is_a?(Hash)
          res = @value.symbolize_keys
          remote_field_name = res[:key] || remote_field_name
          query = res[:query]
          unless query.is_a?(Parse::Query)
            raise ArgumentError, "Invalid Parse::Query object provided in :query field of value: #{@operation.operand}.matches_key_in_query => #{@value}"
          end
          query = query.compile_subquery
        elsif @value.is_a?(Parse::Query)
          # if its a query, then assume key is the same name as operand.
          query = @value.compile_subquery
        else
          raise ArgumentError, "Invalid `:matches_key_in_query` query constraint. It should follow the format: :field.matches_key_in_query => { key: 'key', query: '<Parse::Query>' }"
        end

        { @operation.operand => { :$select => { key: remote_field_name, query: query } } }
      end
    end

    # Equivalent to the `$dontSelect` Parse query operation but for key matching.
    # This matches objects where a field's value does NOT equal another field's value from a different query.
    # This is the inverse of the {MatchesKeyInQueryConstraint}.
    #
    #  # Find users where user.company does NOT equal customer.company
    #  customer_query = Customer.where(:active => true)
    #  user_query = User.where(:company.does_not_match_key => { key: "company", query: customer_query })
    #
    #  # If the local field has the same name as the remote field, you can omit the key
    #  # assumes key: 'company'
    #  user_query = User.where(:company.does_not_match_key => customer_query)
    #
    class DoesNotMatchKeyInQueryConstraint < Constraint
      # @!method does_not_match_key_in_query
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.does_not_match_key_in_query => { key: "remote_field", query: query }
      #  q.where :field.does_not_match_key_in_query => query # assumes same field name
      # @return [DoesNotMatchKeyInQueryConstraint]

      # @!method does_not_match_key
      # Alias for {does_not_match_key_in_query}
      # @return [DoesNotMatchKeyInQueryConstraint]
      constraint_keyword :$dontSelect
      register :does_not_match_key_in_query
      register :does_not_match_key

      # @return [Hash] the compiled constraint.
      def build
        remote_field_name = @operation.operand

        if @value.is_a?(Hash)
          res = @value.symbolize_keys
          remote_field_name = res[:key] || remote_field_name
          query = res[:query]
          unless query.is_a?(Parse::Query)
            raise ArgumentError, "Invalid Parse::Query object provided in :query field of value: #{@operation.operand}.does_not_match_key_in_query => #{@value}"
          end
          query = query.compile_subquery
        elsif @value.is_a?(Parse::Query)
          # if its a query, then assume key is the same name as operand.
          query = @value.compile_subquery
        else
          raise ArgumentError, "Invalid `:does_not_match_key_in_query` query constraint. It should follow the format: :field.does_not_match_key_in_query => { key: 'key', query: '<Parse::Query>' }"
        end

        { @operation.operand => { :$dontSelect => { key: remote_field_name, query: query } } }
      end
    end

    # Equivalent to using the `$regex` Parse query operation with a prefix pattern.
    # This is useful for autocomplete functionality and prefix matching.
    #
    #  # Find users whose name starts with "John"
    #  User.where(:name.starts_with => "John")
    #  # Generates: "name": { "$regex": "^John", "$options": "i" }
    #
    #  # Opt into Unicode-aware case-insensitive matching (Parse Server 8.3.0+
    #  # over REST, MongoDB 6.1+ mongo-direct):
    #  User.where(:name.starts_with => { value: "café", unicode: true })
    #  # Generates: "name": { "$regex": "^café", "$options": "iu" }
    #
    class StartsWithConstraint < Constraint
      # @!method starts_with
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$regex".
      # @example
      #  q.where :field.starts_with => "prefix"
      # @return [StartsWithConstraint]
      constraint_keyword :$regex
      register :starts_with

      # @return [Hash] the compiled constraint.
      def build
        raw, unicode = regex_unicode_option(@value)
        value = self.class.formatted_value(raw)
        unless value.is_a?(String)
          raise ArgumentError, "#{self.class}: Value must be a string for starts_with constraint"
        end

        # Validate length to prevent performance issues
        if value.length > Parse::RegexSecurity::MAX_PATTERN_LENGTH
          raise ArgumentError, "#{self.class}: Value too long (#{value.length} chars, max #{Parse::RegexSecurity::MAX_PATTERN_LENGTH})"
        end

        # Escape special regex characters in the prefix
        escaped_value = Regexp.escape(value)
        regex_pattern = "^#{escaped_value}"

        { @operation.operand => { :$regex => regex_pattern, :$options => (unicode ? "iu" : "i") } }
      end
    end

    # Equivalent to using the `$regex` Parse query operation with a contains pattern.
    # This is useful for case-insensitive text search within fields.
    #
    #  # Find posts whose title contains "parse"
    #  Post.where(:title.contains => "parse")
    #  # Generates: "title": { "$regex": ".*parse.*", "$options": "i" }
    #
    #  # Opt into Unicode-aware case-insensitive matching (Parse Server 8.3.0+
    #  # over REST, MongoDB 6.1+ mongo-direct):
    #  Post.where(:title.contains => { value: "café", unicode: true })
    #  # Generates: "title": { "$regex": ".*café.*", "$options": "iu" }
    #
    class ContainsConstraint < Constraint
      # @!method contains
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$regex".
      # @example
      #  q.where :field.contains => "text"
      # @return [ContainsConstraint]
      constraint_keyword :$regex
      register :contains

      # @return [Hash] the compiled constraint.
      def build
        raw, unicode = regex_unicode_option(@value)
        value = self.class.formatted_value(raw)
        unless value.is_a?(String)
          raise ArgumentError, "#{self.class}: Value must be a string for contains constraint"
        end

        # Validate length to prevent performance issues
        if value.length > Parse::RegexSecurity::MAX_PATTERN_LENGTH
          raise ArgumentError, "#{self.class}: Value too long (#{value.length} chars, max #{Parse::RegexSecurity::MAX_PATTERN_LENGTH})"
        end

        # Escape special regex characters in the search text
        escaped_value = Regexp.escape(value)
        regex_pattern = ".*#{escaped_value}.*"

        { @operation.operand => { :$regex => regex_pattern, :$options => (unicode ? "iu" : "i") } }
      end
    end

    # Equivalent to using the `$regex` Parse query operation with a suffix pattern.
    # This is useful for matching fields that end with a specific string.
    #
    #  # Find files whose name ends with ".pdf"
    #  File.where(:name.ends_with => ".pdf")
    #  # Generates: "name": { "$regex": "\\.pdf$", "$options": "i" }
    #
    #  # Opt into Unicode-aware case-insensitive matching (Parse Server 8.3.0+
    #  # over REST, MongoDB 6.1+ mongo-direct):
    #  Post.where(:title.ends_with => { value: "café", unicode: true })
    #  # Generates: "title": { "$regex": "café$", "$options": "iu" }
    #
    class EndsWithConstraint < Constraint
      # @!method ends_with
      # A registered method on a symbol to create the constraint. Maps to Parse operator "$regex".
      # @example
      #  q.where :field.ends_with => "suffix"
      # @return [EndsWithConstraint]
      constraint_keyword :$regex
      register :ends_with

      # @return [Hash] the compiled constraint.
      def build
        raw, unicode = regex_unicode_option(@value)
        value = self.class.formatted_value(raw)
        unless value.is_a?(String)
          raise ArgumentError, "#{self.class}: Value must be a string for ends_with constraint"
        end

        # Validate length to prevent performance issues
        if value.length > Parse::RegexSecurity::MAX_PATTERN_LENGTH
          raise ArgumentError, "#{self.class}: Value too long (#{value.length} chars, max #{Parse::RegexSecurity::MAX_PATTERN_LENGTH})"
        end

        # Escape special regex characters in the suffix
        escaped_value = Regexp.escape(value)
        regex_pattern = "#{escaped_value}$"

        { @operation.operand => { :$regex => regex_pattern, :$options => (unicode ? "iu" : "i") } }
      end
    end

    # A convenience constraint that combines greater-than-or-equal and less-than-or-equal
    # constraints for date/time range queries. This is equivalent to using both $gte and $lte.
    #
    #  # Find events between two dates
    #  Event.where(:created_at.between_dates => [start_date, end_date])
    #  # Generates: "created_at": { "$gte": start_date, "$lte": end_date }
    #
    class TimeRangeConstraint < Constraint
      # @!method between_dates
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.between_dates => [start_date, end_date]
      # @return [TimeRangeConstraint]
      register :between_dates

      # @return [Hash] the compiled constraint.
      def build
        value = formatted_value
        unless value.is_a?(Array) && value.length == 2
          raise ArgumentError, "#{self.class}: Value must be an array with exactly 2 elements [start_date, end_date]"
        end

        start_date, end_date = value

        # Format the dates using Parse's date formatting
        formatted_start = Parse::Constraint.formatted_value(start_date)
        formatted_end = Parse::Constraint.formatted_value(end_date)

        { @operation.operand => {
          Parse::Constraint::GreaterThanOrEqualConstraint.key => formatted_start,
          Parse::Constraint::LessThanOrEqualConstraint.key => formatted_end,
        } }
      end
    end

    # A general range constraint that combines greater-than-or-equal and less-than-or-equal
    # constraints for numeric, date/time, and string range queries. This is equivalent to using both $gte and $lte.
    # This constraint works with numbers, dates, times, strings (alphabetical), and any comparable values.
    #
    #  # Find products with price between 10 and 50
    #  Product.where(:price.between => [10, 50])
    #  # Generates: "price": { "$gte": 10, "$lte": 50 }
    #
    #  # Find events between two dates
    #  Event.where(:created_at.between => [start_date, end_date])
    #  # Generates: "created_at": { "$gte": start_date, "$lte": end_date }
    #
    #  # Find users with age between 18 and 65
    #  User.where(:age.between => [18, 65])
    #  # Generates: "age": { "$gte": 18, "$lte": 65 }
    #
    #  # Find users with names alphabetically between "Alice" and "John"
    #  User.where(:name.between => ["Alice", "John"])
    #  # Generates: "name": { "$gte": "Alice", "$lte": "John" }
    #
    #  # A Ruby Range works the same way as a 2-element array. An inclusive
    #  # range (`..`) maps its end to $lte, while an exclusive range (`...`)
    #  # maps its end to $lt.
    #  User.where(:age.between => 18..65)
    #  # Generates: "age": { "$gte": 18, "$lte": 65 }
    #
    #  Record.where(:date.between => 5.days.ago...2.days.ago)
    #  # Generates: "date": { "$gte": <5 days ago>, "$lt": <2 days ago> }
    #
    #  # Beginless/endless ranges only constrain the side that is present.
    #  User.where(:age.between => 18..)
    #  # Generates: "age": { "$gte": 18 }
    #
    class BetweenConstraint < Constraint
      # @!method between
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.between => [min_value, max_value]
      # @return [BetweenConstraint]
      register :between

      # @return [Hash] the compiled constraint.
      def build
        return build_range(@value) if @value.is_a?(Range)

        value = formatted_value
        unless value.is_a?(Array) && value.length == 2
          raise ArgumentError, "#{self.class}: Value must be an array with exactly 2 elements [min_value, max_value], or a Range"
        end

        min_value, max_value = value

        # Format the values using Parse's formatting (handles dates, numbers, etc.)
        formatted_min = Parse::Constraint.formatted_value(min_value)
        formatted_max = Parse::Constraint.formatted_value(max_value)

        { @operation.operand => {
          Parse::Constraint::GreaterThanOrEqualConstraint.key => formatted_min,
          Parse::Constraint::LessThanOrEqualConstraint.key => formatted_max,
        } }
      end

      # @!visibility private
      # Extract raw (unformatted) `[min_value, max_value, exclude_max]`
      # bounds from a `between`-style value: a Range (`exclude_max`
      # reflects `exclude_end?`) or a 2-element Array (always inclusive
      # on both ends, matching {#build}'s array branch). Shared with
      # {Parse::Query#where_not_between}, which needs the same bounds
      # to build the negated (`$or` of the two flipped comparisons)
      # form — a shape {BetweenConstraint} itself cannot safely emit
      # from a single constraint's `#build` (see `where_not_between`'s
      # docs for why).
      # @param value [Range, Array] a `between`-style value.
      # @return [Array(Object, Object, Boolean)]
      # @raise [ArgumentError] if `value` isn't a Range or 2-element Array.
      def self.extract_bounds(value)
        if value.is_a?(Range)
          [value.begin, value.end, value.exclude_end?]
        elsif value.is_a?(Array) && value.length == 2
          [value[0], value[1], false]
        else
          raise ArgumentError, "#{name}: Value must be an array with exactly 2 elements [min_value, max_value], or a Range"
        end
      end

      private

      # @return [Hash] the compiled constraint for a Ruby Range value.
      def build_range(range)
        bounds = {}

        unless range.begin.nil?
          bounds[Parse::Constraint::GreaterThanOrEqualConstraint.key] = Parse::Constraint.formatted_value(range.begin)
        end

        unless range.end.nil?
          upper_key = range.exclude_end? ? Parse::Constraint::LessThanConstraint.key : Parse::Constraint::LessThanOrEqualConstraint.key
          bounds[upper_key] = Parse::Constraint.formatted_value(range.end)
        end

        if bounds.empty?
          raise ArgumentError, "#{self.class}: Range must have a begin, an end, or both (ex. 5.., ..25, 5..25)"
        end

        { @operation.operand => bounds }
      end
    end

    # @!visibility private
    # Shared helpers for the four ACL constraint subclasses
    # (`:ACL.readable_by`, `:ACL.readable_by_role`, `:ACL.writable_by`,
    # `:ACL.writable_by_role`). Collects a list of permission strings
    # from a caller-supplied value of User/Role/Pointer/Array/String,
    # using {Parse::Role.all_for_user} (user inputs) and
    # {Parse::Role#all_parent_role_names} (role inputs) so the
    # traversal walks the inheritance direction Parse Server actually
    # enforces. Prior implementations inlined `role.all_child_roles`,
    # which traverses the wrong direction and over-grants.
    module ACLPermissions
      module_function

      # Expand a `:ACL.readable_by` / `:ACL.writable_by` value into a
      # permission-string array. Uses explicit `is_a?` calls (rather
      # than `case/when`) so callers that pass duck-typed mocks with
      # overridden `is_a?` — common in the constraint test suite —
      # continue to route correctly.
      # @param value [Parse::User, Parse::Role, Parse::Pointer, String, Array]
      # @return [Array<String>]
      def collect(value)
        if value.is_a?(Parse::User)
          permissions_for_user(value)
        elsif value.is_a?(Parse::Role)
          permissions_for_role(value)
        elsif value.is_a?(Parse::Pointer)
          permissions_for_pointer(value)
        elsif value.is_a?(Array)
          value.flat_map { |item| collect_array_item(item) }
        elsif value.is_a?(Symbol)
          [symbol_permission(value)]
        elsif value.is_a?(String)
          [normalize_string_permission(value)]
        else
          raise ArgumentError,
                "ACL permission value must be a Parse::User, Parse::Role, " \
                "Parse::Pointer, String, Symbol (:public/:everyone/:world), or " \
                "Array of these (got #{value.class})"
        end
      end

      # @!visibility private
      # Map a Symbol permission (:public / :everyone / :world) to the "*"
      # wildcard. Any other Symbol RAISES rather than silently mapping to a
      # bogus key — a mistyped permission must not quietly weaken the filter.
      def symbol_permission(sym)
        case sym
        when :public, :everyone, :world then "*"
        else
          raise ArgumentError,
                "Unsupported ACL permission Symbol #{sym.inspect}. Use " \
                ":public / :everyone / :world for public access, or pass a " \
                "role name as a String or a Parse::Role."
        end
      end

      # @!visibility private
      # Normalize a String permission: the sentinel "public" maps to the
      # "*" wildcard; every other String is an exact permission key
      # (user objectId or "role:<Name>") used verbatim.
      def normalize_string_permission(str)
        str == "public" ? "*" : str
      end

      # Expand a `:ACL.readable_by_role` / `:ACL.writable_by_role` value
      # into a permission-string array. Differs from {.collect} by
      # auto-prefixing bare strings with `"role:"` and refusing
      # non-role arguments.
      # @param value [Parse::Role, Parse::Pointer, String, Array]
      # @return [Array<String>]
      def collect_role_only(value)
        if value.is_a?(Parse::Role)
          permissions_for_role(value)
        elsif value.is_a?(Parse::Pointer)
          klass = value.parse_class
          if klass == Parse::Model::CLASS_ROLE || klass == "Role"
            permissions_for_role_pointer(value)
          else
            raise ArgumentError,
                  "ACL role-only value pointer must be on _Role (got #{klass.inspect})"
          end
        elsif value.is_a?(Array)
          value.flat_map { |item| collect_role_only_array_item(item) }
        elsif value.is_a?(String)
          [value.start_with?("role:") ? value : "role:#{value}"]
        else
          raise ArgumentError,
                "ACL role-only value must be a Parse::Role, Parse::Role pointer, " \
                "String, or Array of these (got #{value.class})"
        end
      end

      # @!visibility private
      # Array-element variant. An unrecognized element RAISES rather than
      # being silently dropped: a mistyped permission that vanished from
      # the key set would silently weaken the intended ACL filter (a
      # security footgun). The Symbol :none contributes nothing (it is the
      # array-element spelling of "no extra grant").
      def collect_array_item(item)
        if item.is_a?(Parse::User)
          permissions_for_user(item)
        elsif item.is_a?(Parse::Role)
          permissions_for_role(item)
        elsif item.is_a?(Parse::Pointer)
          permissions_for_pointer(item)
        elsif item.is_a?(Symbol)
          item == :none ? [] : [symbol_permission(item)]
        elsif item.is_a?(String)
          [normalize_string_permission(item)]
        else
          raise ArgumentError,
                "Unsupported ACL permission element #{item.inspect} " \
                "(#{item.class}) in array. Expected a Parse::User / Parse::Role / " \
                "Parse::Pointer, a permission String, or :public/:everyone/:world."
        end
      end

      # @!visibility private
      # Array-element variant for the role-only collectors.
      def collect_role_only_array_item(item)
        if item.is_a?(Parse::Role)
          permissions_for_role(item)
        elsif item.is_a?(Parse::Pointer)
          klass = item.parse_class
          if klass == Parse::Model::CLASS_ROLE || klass == "Role"
            permissions_for_role_pointer(item)
          else
            []
          end
        elsif item.is_a?(String)
          [item.start_with?("role:") ? item : "role:#{item}"]
        else
          []
        end
      end

      # Compile a final permission-string array into an aggregation
      # pipeline match-stage on the requested permission field. The
      # `$exists: false` branch is appended by {Parse::ACL.read_predicate}
      # / {Parse::ACL.write_predicate} so a missing `_rperm`/`_wperm`
      # (treated as public by Parse Server) still matches.
      # @param permissions [Array<String>]
      # @param field [String] `"_rperm"` or `"_wperm"`.
      # @return [Hash] aggregation-pipeline wrapper compatible with
      #   {Parse::Query}'s constraint-build contract.
      # @param strict [Boolean] when true, build an EXACT match: suppress
      #   both the implicit public `"*"` grant AND the missing-field
      #   (`$exists: false`) branch, so only rows whose `_rperm`/`_wperm`
      #   literally contains one of `permissions` match. Used by the
      #   `readable_by(..., strict: true)` / `readable_by_exact` surface.
      def pipeline(permissions, field:, strict: false)
        deduped = permissions.compact.reject(&:empty?).uniq
        if deduped.empty?
          raise ArgumentError, "no valid permissions found in provided value"
        end
        predicate = if field == "_rperm"
            Parse::ACL.read_predicate(deduped, include_public: !strict, include_missing: !strict)
          else
            Parse::ACL.write_predicate(deduped, include_public: !strict, include_missing: !strict)
          end
        { "__aggregation_pipeline" => [{ "$match" => predicate }] }
      end

      # @!visibility private
      # Whether a `readable_by` / `writable_by` value expresses "no
      # permissions" (master-key-only): `nil`, an empty Array, the String
      # `"none"`, or the Symbol `:none`. These map to {.empty_pipeline}.
      def empty_intent?(value)
        return true if value.nil?
        return true if value == "none" || value == :none
        return true if value.is_a?(Array) && value.empty?
        false
      end

      # @!visibility private
      # The match for "no permissions": an explicit empty array. A missing
      # `_rperm`/`_wperm` is treated by Parse Server as PUBLIC — the
      # opposite of master-only — so it must NOT match here. `$eq: []`
      # already excludes a missing field (missing != []); the +$exists:
      # true+ guard documents that intent.
      # @param field [String] `"_rperm"` or `"_wperm"`.
      def empty_pipeline(field:)
        { "__aggregation_pipeline" => [
          { "$match" => { field => { "$exists" => true, "$eq" => [] } } },
        ] }
      end

      # @!visibility private
      # Permission keys for a `not_readable_by` / `not_writable_by` value:
      # the expanded grant set (user→roles, role→parent roles) PLUS the
      # public `"*"` wildcard. A public row is readable/writable by everyone,
      # so it must be EXCLUDED from a "not readable/writable by X" result —
      # hence `"*"` is added to the `$nin` set. Returns `[]` for an
      # empty-intent value (no negation constraint is applied).
      # @return [Array<String>]
      def collect_for_negation(value)
        return [] if empty_intent?(value)
        (collect(value) + ["*"]).compact.reject(&:empty?).uniq
      end

      # @!visibility private
      def permissions_for_user(user)
        return [] unless user.id.present?
        perms = [user.id]
        begin
          Parse::Role.all_for_user(user, max_depth: 5).each do |name|
            perms << "role:#{name}"
          end
        rescue
          # Fall through with just the user ID; role expansion is
          # best-effort and a transient lookup failure must not turn a
          # legitimate user query into an exception.
        end
        perms
      end

      # @!visibility private
      def permissions_for_role(role)
        return [] unless role.respond_to?(:name) && role.name.present?
        begin
          names = role.all_parent_role_names(max_depth: 5)
          # The role's OWN name must always be present: an unpersisted role
          # (id still nil) yields [] from the upward-inheritance walk, which
          # would otherwise drop the role entirely and raise "no valid
          # permissions". Self is included idempotently for persisted roles.
          (Array(names) + [role.name]).uniq.map { |name| "role:#{name}" }
        rescue
          ["role:#{role.name}"]
        end
      end

      # @!visibility private
      def permissions_for_pointer(ptr)
        klass = ptr.parse_class
        if klass == Parse::Model::CLASS_USER || klass == "User"
          return [] unless ptr.id.present?
          perms = [ptr.id]
          begin
            Parse::Role.all_for_user(ptr, max_depth: 5).each do |name|
              perms << "role:#{name}"
            end
          rescue
          end
          perms
        elsif klass == Parse::Model::CLASS_ROLE || klass == "Role"
          permissions_for_role_pointer(ptr)
        else
          []
        end
      end

      # @!visibility private
      def permissions_for_role_pointer(ptr)
        role = ptr.respond_to?(:fetch) ? ptr.fetch : nil
        permissions_for_role(role)
      rescue
        []
      end
    end

    # A constraint for filtering objects based on ACL read permissions.
    # This constraint queries the MongoDB _rperm field directly.
    # Strings are used as exact permission values (user IDs or "role:RoleName" format).
    #
    # For role-based filtering with automatic "role:" prefix, use readable_by_role instead.
    #
    #  # Find objects readable by a specific user object (fetches user's roles automatically)
    #  Post.where(:ACL.readable_by => user)
    #
    #  # Find objects readable by exact permission strings (no prefix added)
    #  Post.where(:ACL.readable_by => "user123")           # User ID
    #  Post.where(:ACL.readable_by => "role:Admin")        # Role with explicit prefix
    #  Post.where(:ACL.readable_by => ["user123", "role:Admin"])
    #
    class ACLReadableByConstraint < Constraint
      # @!method readable_by
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :ACL.readable_by => user_or_permission_strings
      # @return [ACLReadableByConstraint]
      register :readable_by

      # @return [Boolean] whether to compile an EXACT match (suppress the
      #   implicit public `"*"` grant and the missing-field branch).
      #   Overridden by {ACLReadableByExactConstraint}.
      def strict?
        false
      end

      # @return [Hash] the compiled constraint using _rperm field.
      def build
        # Use @value directly to preserve type information before
        # formatted_value converts to pointers.
        value = @value

        # "No permissions" intent (nil / [] / "none" / :none) matches
        # objects whose _rperm is an explicit empty array — master-key-only
        # documents. A missing _rperm is public (the opposite of "none"), so
        # {ACLPermissions.empty_pipeline} deliberately does NOT match it.
        return ACLPermissions.empty_pipeline(field: "_rperm") if ACLPermissions.empty_intent?(value)

        permissions = ACLPermissions.collect(value)
        ACLPermissions.pipeline(permissions, field: "_rperm", strict: strict?)
      end
    end

    # Strict variant of {ACLReadableByConstraint}: matches ONLY rows whose
    # `_rperm` literally contains one of the resolved permissions — no
    # implicit public `"*"` and no missing-`_rperm` (public-by-absence) rows.
    # Reached via `Query#readable_by(value, strict: true)` or the
    # `:ACL.readable_by_exact` symbol operator. Use this for ownership /
    # security audits ("which rows explicitly grant this principal") rather
    # than access simulation ("what can this principal read").
    class ACLReadableByExactConstraint < ACLReadableByConstraint
      register :readable_by_exact

      def strict?
        true
      end
    end

    # A constraint for filtering objects readable by specific role names.
    # Automatically adds "role:" prefix to role names.
    #
    #  # Find objects readable by Admin role (string - adds role: prefix)
    #  Post.where(:ACL.readable_by_role => "Admin")
    #
    #  # Find objects readable by Role object
    #  Post.where(:ACL.readable_by_role => admin_role)
    #
    #  # Find objects readable by multiple roles
    #  Post.where(:ACL.readable_by_role => ["Admin", "Moderator"])
    #
    class ACLReadableByRoleConstraint < Constraint
      # @!method readable_by_role
      # @example
      #  q.where :ACL.readable_by_role => "Admin"
      # @return [ACLReadableByRoleConstraint]
      register :readable_by_role

      # @return [Boolean] whether to compile an EXACT match. Overridden by
      #   {ACLReadableByRoleExactConstraint}.
      def strict?
        false
      end

      # @return [Hash] the compiled constraint using _rperm field.
      def build
        permissions = ACLPermissions.collect_role_only(@value)
        ACLPermissions.pipeline(permissions, field: "_rperm", strict: strict?)
      end
    end

    # Strict variant of {ACLReadableByRoleConstraint}. See
    # {ACLReadableByExactConstraint}.
    class ACLReadableByRoleExactConstraint < ACLReadableByRoleConstraint
      register :readable_by_role_exact

      def strict?
        true
      end
    end

    # A constraint for filtering objects based on ACL write permissions.
    # This constraint queries the MongoDB _wperm field directly.
    # Strings are used as exact permission values (user IDs or "role:RoleName" format).
    #
    # For role-based filtering with automatic "role:" prefix, use writable_by_role instead.
    #
    #  # Find objects writable by a specific user object (fetches user's roles automatically)
    #  Post.where(:ACL.writable_by => user)
    #
    #  # Find objects writable by exact permission strings (no prefix added)
    #  Post.where(:ACL.writable_by => "user123")           # User ID
    #  Post.where(:ACL.writable_by => "role:Admin")        # Role with explicit prefix
    #  Post.where(:ACL.writable_by => ["user123", "role:Admin"])
    #
    class ACLWritableByConstraint < Constraint
      # @!method writable_by
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :ACL.writable_by => user_or_permission_strings
      # @return [ACLWritableByConstraint]
      register :writable_by

      # @return [Boolean] whether to compile an EXACT match. Overridden by
      #   {ACLWritableByExactConstraint}.
      def strict?
        false
      end

      # @return [Hash] the compiled constraint using _wperm field.
      def build
        # Use @value directly to preserve type information before
        # formatted_value converts to pointers.
        value = @value

        # "No permissions" intent (nil / [] / "none" / :none) — see
        # {ACLReadableByConstraint#build}.
        return ACLPermissions.empty_pipeline(field: "_wperm") if ACLPermissions.empty_intent?(value)

        permissions = ACLPermissions.collect(value)
        ACLPermissions.pipeline(permissions, field: "_wperm", strict: strict?)
      end
    end

    # Strict variant of {ACLWritableByConstraint}. See
    # {ACLReadableByExactConstraint}.
    class ACLWritableByExactConstraint < ACLWritableByConstraint
      register :writable_by_exact

      def strict?
        true
      end
    end

    # A constraint for filtering objects writable by specific role names.
    # Automatically adds "role:" prefix to role names.
    #
    #  # Find objects writable by Admin role (string - adds role: prefix)
    #  Post.where(:ACL.writable_by_role => "Admin")
    #
    #  # Find objects writable by Role object
    #  Post.where(:ACL.writable_by_role => admin_role)
    #
    #  # Find objects writable by multiple roles
    #  Post.where(:ACL.writable_by_role => ["Admin", "Moderator"])
    #
    class ACLWritableByRoleConstraint < Constraint
      # @!method writable_by_role
      # @example
      #  q.where :ACL.writable_by_role => "Admin"
      # @return [ACLWritableByRoleConstraint]
      register :writable_by_role

      # @return [Boolean] whether to compile an EXACT match. Overridden by
      #   {ACLWritableByRoleExactConstraint}.
      def strict?
        false
      end

      # @return [Hash] the compiled constraint using _wperm field.
      def build
        permissions = ACLPermissions.collect_role_only(@value)
        ACLPermissions.pipeline(permissions, field: "_wperm", strict: strict?)
      end
    end

    # Strict variant of {ACLWritableByRoleConstraint}. See
    # {ACLReadableByExactConstraint}.
    class ACLWritableByRoleExactConstraint < ACLWritableByRoleConstraint
      register :writable_by_role_exact

      def strict?
        true
      end
    end

    # A constraint for comparing pointer fields through linked objects using MongoDB aggregation.
    # This allows comparing ObjectA.field1 with ObjectA.linkedObject.field2 where both are pointers.
    #
    #  # Find ObjectA where ObjectA.author equals ObjectA.project.owner
    #  ObjectA.where(:author.equals_linked_pointer => { through: :project, field: :owner })
    #
    #  # This generates a MongoDB aggregation pipeline with $lookup and $expr
    #  # to compare pointer fields across linked documents
    #
    class PointerEqualsLinkedPointerConstraint < Constraint
      # @!method equals_linked_pointer
      # A registered method on a symbol to create the constraint.
      # @example
      #  q.where :field.equals_linked_pointer => { through: :linked_field, field: :target_field }
      # @return [PointerEqualsLinkedPointerConstraint]
      register :equals_linked_pointer

      # @return [Hash] the compiled constraint.
      def build
        unless @value.is_a?(Hash) && @value[:through] && @value[:field]
          raise ArgumentError, "equals_linked_pointer requires: { through: :linked_field, field: :target_field }"
        end

        through_field = @value[:through]
        target_field = @value[:field]
        local_field = @operation.operand

        # Determine the target collection name from the through field
        # Use classify to convert field name to class name (e.g., :project -> "Project")
        target_collection = through_field.to_s.classify

        # Format field names according to Parse conventions
        # Pointer fields in MongoDB are stored with _p_ prefix. The local and
        # through fields are columns of the queried class; the target field is
        # a column of the linked class, so it uses that class's names.
        formatted_through = "_p_" + Parse::Query.format_field(through_field)
        formatted_target = "_p_" + Parse::Query.with_field_aliases(target_collection) do
          Parse::Query.format_field(target_field)
        end
        formatted_local = "_p_" + Parse::Query.format_field(local_field)

        # Build the aggregation pipeline
        # Use clean alias name without _p_ prefix for readability
        lookup_alias = "#{through_field.to_s.camelize(:lower)}_data"

        # Parse stores pointers as "ClassName$objectId" strings
        # We need to extract just the objectId part after the $
        pipeline = [
          {
            "$addFields" => {
              "#{formatted_through}_id" => {
                "$substr" => [
                  "$#{formatted_through}",
                  target_collection.length + 1,  # Skip "ClassName$"
                  -1,  # Rest of string
                ],
              },
            },
          },
          {
            "$lookup" => {
              "from" => target_collection,
              "localField" => formatted_through,
              "foreignField" => "_id",
              "as" => lookup_alias,
            },
          },
          {
            "$match" => {
              "$expr" => {
                "$eq" => [
                  { "$arrayElemAt" => ["$#{lookup_alias}.#{formatted_target}", 0] },
                  "$#{formatted_local}",
                ],
              },
            },
          },
        ]

        # Return a special marker that indicates this needs aggregation pipeline processing
        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Constraint for comparing pointer fields where they do NOT equal through linked objects.
    # Uses MongoDB's $lookup to join collections and $expr with $ne to compare fields.
    #
    # Usage:
    #   Document.where(:project.does_not_equal_linked_pointer => { through: :post, field: :project })
    #
    # This generates a MongoDB aggregation pipeline that:
    # 1. Uses $lookup to join the linked collection
    # 2. Uses $match with $expr and $ne to find records where fields do NOT match
    #
    # @example Find assets where the project does not equal the post's project
    #   Document.where(:project.does_not_equal_linked_pointer => {
    #     through: :post,
    #     field: :project
    #   })
    class DoesNotEqualLinkedPointerConstraint < Constraint
      register :does_not_equal_linked_pointer

      # Builds the MongoDB aggregation pipeline for the does-not-equal-linked-pointer constraint
      # @return [Hash] Hash containing the aggregation pipeline
      # @raise [ArgumentError] if required parameters are missing or invalid
      def build
        # Validate that value is a hash with required keys
        unless @value.is_a?(Hash) && @value[:through] && @value[:field]
          raise ArgumentError, "DoesNotEqualLinkedPointerConstraint requires a hash with :through and :field keys"
        end

        through_field = @value[:through]
        target_field = @value[:field]

        # Determine the collection name for the lookup (Rails pluralization)
        through_class_name = through_field.to_s.classify
        lookup_collection = through_class_name

        # Convert field names to Parse format with _p_ prefix for pointers.
        # The local and through fields are columns of the queried class; the
        # target field is a column of the linked class, so it uses that
        # class's names.
        local_field_name = format_field_name(@operation.operand, is_pointer: true)
        through_field_name = format_field_name(through_field, is_pointer: true)
        target_field_name = Parse::Query.with_field_aliases(lookup_collection) do
          format_field_name(target_field, is_pointer: true)
        end

        # Generate unique alias name for the joined data (use clean name without _p_ prefix)
        lookup_alias = "#{through_field.to_s.camelize(:lower)}_data"

        # Build the MongoDB aggregation pipeline
        pipeline = []

        # Parse stores pointers as "ClassName$objectId" strings
        # We need to extract just the objectId part after the $
        # Stage 1: Add field with extracted objectId
        add_fields_stage = {
          "$addFields" => {
            "#{through_field_name}_id" => {
              "$substr" => [
                "$#{through_field_name}",
                lookup_collection.length + 1,  # Skip "ClassName$"
                -1,  # Rest of string
              ],
            },
          },
        }
        pipeline << add_fields_stage

        # Stage 2: $lookup to join the linked collection
        lookup_stage = {
          "$lookup" => {
            "from" => lookup_collection,
            "localField" => through_field_name,
            "foreignField" => "_id",
            "as" => lookup_alias,
          },
        }
        pipeline << lookup_stage

        # Stage 2: $match with $expr to compare the fields using $ne (not equal)
        match_stage = {
          "$match" => {
            "$expr" => {
              "$ne" => [
                { "$arrayElemAt" => ["$#{lookup_alias}.#{target_field_name}", 0] },
                "$#{local_field_name}",
              ],
            },
          },
        }
        pipeline << match_stage

        # Return a special marker that indicates this needs aggregation pipeline processing
        { "__aggregation_pipeline" => pipeline }
      end

      private

      # Formats a field name with {Parse::Query.format_field} (so declared
      # `field:` names in the current alias scope are honored) and adds the
      # _p_ prefix for pointer fields in MongoDB.
      # @param field [Symbol, String] the field name to format
      # @param is_pointer [Boolean] whether this field is a pointer field
      # @return [String] the formatted field name
      def format_field_name(field, is_pointer: true)
        formatted = Parse::Query.format_field(field)
        # Add _p_ prefix for pointer fields as they're stored that way in MongoDB
        is_pointer ? "_p_#{formatted}" : formatted
      end
    end

    # @deprecated Thin alias of {ACLReadableByConstraint}. The `:readable_by`
    #   operator is registered by {ACLReadableByConstraint}; this constant is
    #   retained only so any code referencing it keeps working. The previous
    #   standalone implementation (no role expansion, no implicit public
    #   `"*"`, divergent empty-ACL shape) has been removed — it never backed
    #   the `:readable_by` operator and silently disagreed with it.
    class ReadableByConstraint < ACLReadableByConstraint
    end

    # @deprecated Alias of {ACLWritableByConstraint}. The British-spelled
    #   `:writeable_by` operator now resolves to the SAME public-inclusive,
    #   role-expanding implementation as `:writable_by` — previously it was a
    #   separate, strict, non-expanding constraint, so the one-letter spelling
    #   difference silently changed query semantics. For the old exact-match
    #   behavior (no implicit public, no role expansion, no missing-field),
    #   use `readable_by(..., strict: true)` / `writable_by(..., strict: true)`
    #   or the `:writable_by_exact` operator.
    class WriteableByConstraint < ACLWritableByConstraint
      register :writeable_by
    end

    # @deprecated Alias of {ACLWritableByConstraint}; see {WriteableByConstraint}.
    class WritableByConstraint < ACLWritableByConstraint
    end

    # ACL NOT Readable By Constraint
    # Query objects that are NOT readable by the specified users/roles.
    # Useful for finding objects hidden from specific users.
    #
    # @example Find objects NOT readable by a user (hidden from them)
    #   Song.query.where(:acl.not_readable_by => current_user)
    #
    # @example Find objects NOT publicly readable
    #   Song.query.where(:acl.not_readable_by => "*")
    #   Song.query.where(:acl.not_readable_by => :public)
    #
    # @note "Not readable by X" excludes rows readable by X *directly*, *via
    #   any role X inherits*, AND *publicly* — so a User value expands its
    #   roles and the public `"*"` is always added to the exclusion set.
    # @note This constraint uses aggregation pipeline because Parse Server
    #   restricts direct queries on the internal _rperm field.
    class NotReadableByConstraint < Constraint
      register :not_readable_by

      def build
        keys = ACLPermissions.collect_for_negation(@value)
        return { "__aggregation_pipeline" => [] } if keys.empty?

        # Find objects whose _rperm EXISTS and does NOT contain any of the
        # keys. The `$exists: true` guard is essential: Parse Server treats a
        # missing `_rperm` as publicly readable, and MongoDB's `$nin` matches
        # documents where the field is absent. Without the guard,
        # `not_readable_by("*")` (i.e. #not_publicly_readable) would MATCH the
        # public-by-absence rows it is meant to exclude — inverting the result
        # and giving a security audit a false sense of safety.
        pipeline = [
          {
            "$match" => {
              "_rperm" => { "$exists" => true, "$nin" => keys },
            },
          },
        ]

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # ACL NOT Writable By Constraint
    # Query objects that are NOT writable by the specified users/roles.
    #
    # @example Find objects NOT writable by a user
    #   Song.query.where(:acl.not_writeable_by => current_user)
    #
    # @note This constraint uses aggregation pipeline because Parse Server
    #   restricts direct queries on the internal _wperm field.
    class NotWriteableByConstraint < Constraint
      register :not_writeable_by

      def build
        keys = ACLPermissions.collect_for_negation(@value)
        return { "__aggregation_pipeline" => [] } if keys.empty?

        # See {NotReadableByConstraint#build}: the `$exists: true` guard
        # prevents a missing `_wperm` (publicly writable per Parse Server)
        # from matching `$nin`, which would otherwise make
        # #not_publicly_writable report write-exposed objects as safe.
        pipeline = [
          {
            "$match" => {
              "_wperm" => { "$exists" => true, "$nin" => keys },
            },
          },
        ]

        { "__aggregation_pipeline" => pipeline }
      end
    end

    # Alias for not_writeable_by (American spelling)
    class NotWritableByConstraint < NotWriteableByConstraint
      register :not_writable_by
    end

    # ACL Private/Master-Key-Only Constraint
    # Query objects with completely empty ACL (no read or write permissions).
    # These objects can only be accessed with the master key.
    #
    # @example Find all private objects
    #   Song.query.where(:acl.private_acl => true)
    #
    # @example Find all non-private objects (have some permissions)
    #   Song.query.where(:acl.private_acl => false)
    #
    # @note This constraint uses aggregation pipeline because Parse Server
    #   restricts direct queries on internal ACL fields.
    class PrivateAclConstraint < Constraint
      register :private_acl
      register :master_key_only

      def build
        # A truly private (master-key-only) object has an EXPLICIT empty
        # _rperm AND an explicit empty _wperm. A MISSING _rperm/_wperm is
        # treated by Parse Server as PUBLIC — the opposite of private — so
        # the `$exists: true` guards are required and the missing-field
        # branch must NOT be matched (this is the bug-fixed shape: the
        # previous version OR'd in `{$exists: false}`, wrongly classifying
        # the most-public rows as private).
        private_match = {
          "$and" => [
            { "_rperm" => { "$exists" => true, "$eq" => [] } },
            { "_wperm" => { "$exists" => true, "$eq" => [] } },
          ],
        }

        # `private_acl => false` is the exact complement: every object that
        # is NOT fully master-key-only — those with any read/write grant AND
        # those with a missing (public) _rperm/_wperm.
        match = @value == true ? private_match : { "$nor" => [private_match] }

        { "__aggregation_pipeline" => [{ "$match" => match }] }
      end
    end
  end
end
