# encoding: UTF-8
# frozen_string_literal: true

require "active_support"
require "active_support/json"

module Parse

  # Represents a response from Parse server. A response can also
  # be a set of responses (from a Batch response).
  class Response
    include Enumerable

    # Code for an unknown error.
    ERROR_INTERNAL = 1
    # Code when the server returns a 500 or is non-responsive.
    ERROR_SERVICE_UNAVAILABLE = 2
    # Code when the request times out.
    ERROR_TIMEOUT = 124
    # Code when the requests per second limit as been exceeded.
    ERROR_EXCEEDED_BURST_LIMIT = 155
    # Code when a request carrying a previously-seen `X-Parse-Request-Id` is
    # rejected by Parse Server's idempotency layer (the request was already
    # applied). Surfaced as {Parse::Error::DuplicateRequestError}.
    ERROR_DUPLICATE_REQUEST = 159
    # Code when a requested record is not found.
    ERROR_OBJECT_NOT_FOUND = 101
    # Code when the username is missing in request.
    ERROR_USERNAME_MISSING = 200
    # Code when the password is missing in request.
    ERROR_PASSWORD_MISSING = 201
    # Code when the username is already in the system.
    ERROR_USERNAME_TAKEN = 202
    # Code when the email is already in the system.
    ERROR_EMAIL_TAKEN = 203
    # Code when the email is not found
    ERROR_EMAIL_NOT_FOUND = 205
    # Code when the email is invalid
    ERROR_EMAIL_INVALID = 125
    # Code returned for invalid or expired session tokens (Parse Server).
    ERROR_INVALID_SESSION_TOKEN = 209
    # Code returned for operations that are not permitted under the
    # caller's ACL / CLP / authentication scope. Parse Server uses
    # this code for both "you are not authenticated for this" and
    # "you are authenticated, but not authorized" — see
    # {#permission_denied?} for the SDK-friendly predicate.
    ERROR_OPERATION_FORBIDDEN = 119

    # The field name for the error.
    ERROR = "error".freeze
    # The field name for the success.
    SUCCESS = "success".freeze
    # The field name for the error code.
    CODE = "code".freeze
    # The field name for the results of the request.
    RESULTS = "results".freeze
    # The field name for the count result in a count response.
    COUNT = "count".freeze

    # The Retry-After header name.
    RETRY_AFTER = "Retry-After".freeze

    # @!attribute [rw] parse_class
    #  @return [String] the Parse class for this request
    # @!attribute [rw] code
    #  @return [Integer] the error code
    # @!attribute [rw] error
    #  @return [Integer] the error message
    # @!attribute [rw] result
    #  @return [Hash] the body of the response result.
    # @!attribute [rw] http_status
    #  @return [Integer] the HTTP status code from the response.
    # @!attribute [rw] request
    #  @return [Integer] the Parse::Request that generated this response.
    #  @see Parse::Request
    # @!attribute [rw] headers
    #  @return [Hash] the HTTP response headers.
    attr_accessor :parse_class, :code, :error, :result, :http_status,
                  :request, :headers
    # You can query Parse for counting objects, which may not actually have
    # results. A failed response always counts 0, however it was built: from
    # an error body, by {.error_response}, or by marking a parsed response as
    # failed afterwards (as the client does for a gateway or transport
    # failure).
    # @return [Integer] the count result from a count query request.
    def count
      error? ? 0 : @count
    end

    # Get the Retry-After header value as seconds.
    # The Retry-After header can be either a number of seconds or an HTTP-date.
    # @return [Integer, nil] seconds to wait before retrying, or nil if not present.
    def retry_after
      return nil unless @headers.is_a?(Hash)
      value = @headers[RETRY_AFTER] || @headers["retry-after"]
      return nil if value.nil?

      # Try parsing as integer (seconds)
      if value.to_s =~ /\A\d+\z/
        value.to_i
      else
        # Try parsing as HTTP-date
        begin
          date = Time.httpdate(value.to_s)
          delay = (date - Time.now).ceil
          delay > 0 ? delay : 1
        rescue ArgumentError
          nil
        end
      end
    end

    # Create an instance with a Parse response JSON hash.
    # @param res [Hash] the JSON hash
    def initialize(res = {})
      @http_status = 0
      @count = 0
      @batch_response = false # by default, not a batch response
      @result = nil
      # If a string is used for initializing, treat it as JSON
      # check for string to not be 'OK' since that is the health check API response
      res = JSON.parse(res) if res.is_a?(String) && res != "OK".freeze
      # If it is a hash (or parsed JSON), then parse the result.
      parse_result!(res) if res.is_a?(Hash)
      # if the result is an Array, then most likely it is a set of responses
      # from using a Batch API.
      if res.is_a?(Array)
        @batch_response = true
        @result = res || []
        @count = @result.count
      end
      #if none match, set pure result
      @result = res if @result.nil?
    end

    # true if this was a batch response.
    def batch?
      @batch_response
    end

    # If it is a batch response, we'll create an array of Response objects for each
    # of the ones in the batch.
    #
    # Each entry is classified by its envelope key, not by its contents. A
    # `success` entry is always a successful response, even when the saved
    # object carries a column named `code` or `error` (for example one set by a
    # beforeSave trigger). An `error` entry is always a failed response. An
    # entry with neither key, or one that is not a Hash, is malformed and is
    # reported as a failed response so the caller never treats it as a write
    # that landed.
    # @return [Array<Parse::Response>] an array of Response objects.
    def batch_responses
      return [self] unless @batch_response
      # if batch response, generate array based on the response hash.
      @result.map do |r|
        if r.is_a?(Hash) && r.key?(SUCCESS)
          Parse::Response.success_entry(r[SUCCESS])
        elsif r.is_a?(Hash) && r[ERROR].is_a?(Hash)
          Parse::Response.error_response(
            r[ERROR][CODE] || ERROR_INTERNAL,
            r[ERROR][ERROR] || "Unknown batch error",
          )
        elsif r.is_a?(Hash) && r.key?(ERROR)
          Parse::Response.error_response(ERROR_INTERNAL, r[ERROR].to_s)
        else
          Parse::Response.error_response(ERROR_INTERNAL, "Malformed batch response entry")
        end
      end
    end

    # Build a successful response from a result hash. Unlike {#initialize},
    # a `code` or `error` key in the hash is kept as data and never turns the
    # response into a failure.
    # @param result [Hash, Object] the result body.
    # @return [Parse::Response]
    def self.success_entry(result)
      r = new(result.is_a?(Hash) ? result : {})
      r.code = nil
      r.error = nil
      r.result = result unless result.is_a?(Hash)
      r
    end

    # Build a failed response with the given code and message.
    # @param code [Integer] the Parse error code.
    # @param message [String] the error message.
    # @param http_status [Integer] the HTTP status to record.
    # @return [Parse::Response]
    def self.error_response(code, message, http_status: 0)
      r = new
      r.code = code
      r.error = message
      r.http_status = http_status
      r
    end

    # This method takes the result hash and determines if it is a regular
    # parse query result, object result or a count result. The response should
    # be a hash either containing the result data or the error.
    def parse_result!(h)
      @result = {}
      return unless h.is_a?(Hash)
      @code = h[CODE]
      @error = h[ERROR]
      if h[RESULTS].is_a?(Array)
        @result = h[RESULTS]
        @count = h[COUNT] || @result.count
      else
        @result = h
        # A single object counts as one result. An error body reads as 0
        # through #count, which checks #error?; the stored value stays 1 so
        # {.success_entry}, which clears `code` / `error` on an object that
        # has columns with those names, still counts it.
        @count = 1
      end
    end

    alias_method :parse_results!, :parse_result!

    # true if the response is successful.
    # @see #error?
    def success?
      @code.nil? && @error.nil?
    end

    # true if the response has an error code.
    # @see #success?
    def error?
      !success?
    end

    # true if the response has an error code of 'object not found'
    # @see ERROR_OBJECT_NOT_FOUND
    def object_not_found?
      @code == ERROR_OBJECT_NOT_FOUND
    end

    # true if the response indicates the caller is not authorized to
    # perform the requested operation. Parse Server signals authorization
    # failure in two shapes that no-master-key clients commonly hit:
    #
    # - HTTP 403 with no body (sometimes 401) — recorded as
    #   `http_status` only, with no error code in the JSON.
    # - HTTP 400 + error code 119 (`OPERATION_FORBIDDEN`) — typical for
    #   CLP and `protectedFields` denials.
    # - HTTP 400 + error code 209 (`INVALID_SESSION_TOKEN`) — session
    #   token missing, revoked, or expired.
    #
    # This predicate normalizes those into a single check so client code
    # doesn't have to remember both the HTTP-status and code-only paths.
    # @return [Boolean]
    def permission_denied?
      return true if @http_status == 401 || @http_status == 403
      @code == ERROR_OPERATION_FORBIDDEN || @code == ERROR_INVALID_SESSION_TOKEN
    end

    # @return [Array] the result data from the response.
    def results
      return [] if @result.nil?
      @result.is_a?(Array) ? @result : [@result]
    end

    # @return [Object] the first thing in the result array.
    def first
      @result.is_a?(Array) ? @result.first : @result
    end

    # Iterate through each result item.
    # @yieldparam [Object] a result entry.
    def each(&block)
      return enum_for(:each) unless block_given?
      results.each(&block)
      self
    end

    # A summary that never prints result values: login, signup, and
    # `users/me` responses carry a live `sessionToken` (and sometimes
    # `authData`), and any other row can carry private data, so inspect
    # shows only the shape of the result.
    # @!visibility private
    def inspect
      if error?
        "#<#{self.class} @code=#{code} @error='#{safe_error_text}' @http_status=#{http_status.inspect}>"
      else
        "#<#{self.class} @http_status=#{http_status.inspect} @result=#{result_summary}>"
      end
    end

    # @return [String] JSON encoded object, or an error string. Credential
    #   fields (`sessionToken`, `password`, `authData`, MFA recovery codes
    #   and secrets, keys) are replaced with a placeholder, and credential
    #   text inside string values (`password=x`, `X-Parse-Master-Key: mk`)
    #   is filtered too, so printing the response with `to_s` or `inspect`
    #   does not leak a live session token. The error form has its text redacted and control characters
    #   escaped. `#result`, `#to_json`, and `#as_json` return the raw values
    #   by design; do not log those.
    def to_s
      if error?
        return "[E-#{@code}] #{safe_request_text} : #{safe_error_text} (#{@http_status})"
      end
      result = redacted_result
      return Parse::Middleware::BodyBuilder.redact_patterns(result) if result.is_a?(String)
      # Text patterns run on string values before encoding, never on the
      # encoded JSON, so escaped quotes cannot defeat them or corrupt it.
      Parse::Middleware::BodyBuilder.redact_string_values!(result).to_json
    end

    private

    # Maximum error text length kept in `to_s` / `inspect`.
    SAFE_ERROR_TEXT_LENGTH = 1_000

    # The server's error text with credentials redacted, truncated, and
    # control characters escaped, matching what the client logs.
    def safe_error_text
      text = Parse::Middleware::BodyBuilder.redact(@error.to_s)[0, SAFE_ERROR_TEXT_LENGTH]
      Parse::TerminalSafe.sanitize_line(text)
    rescue StandardError
      "[unprintable error]"
    end

    # The request line (method and path, including any query string) with
    # credentials redacted and control characters escaped.
    def safe_request_text
      Parse::TerminalSafe.sanitize_line(Parse::Middleware::BodyBuilder.redact(@request.to_s))
    rescue StandardError
      "[unprintable request]"
    end

    # Class and size of the result, without its values.
    def result_summary
      case @result
      when Array then "Array(#{@result.size})"
      when Hash then "Hash(#{@result.size} keys)"
      when nil then "nil"
      else @result.class.name
      end
    end

    # A deep copy of the result with credential fields replaced.
    def redacted_result
      return @result unless @result.is_a?(Hash) || @result.is_a?(Array)
      copy = JSON.parse(@result.to_json)
      Parse::Middleware::BodyBuilder.scrub_sensitive!(copy)
    rescue StandardError
      "[unprintable result]"
    end
  end
end
