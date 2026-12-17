# encoding: UTF-8
# frozen_string_literal: true

require_relative "../../test_helper"

# Unit tests for the `raise_on_error:` option on the aggregation helpers:
# Parse::Query#group_by, #group_by_date, #aggregate, #sum / #average / #min /
# #max, #count_distinct, #distinct, #count, #results / #first / #all, and
# Parse::Aggregation, plus the query-level `raise_on_error` option.
# By default a failed REST aggregate reads as an empty value (`{}`, `[]`,
# `0` or `nil`, the same as a pipeline with no rows); with
# `raise_on_error: true` the failure raises Parse::Error with the server's
# code, and a malformed success response raises Parse::Error::ProtocolError.
class GroupAggregationRaiseOnErrorTest < Minitest::Test
  # Minimal client stub: returns the given response from aggregate_pipeline
  # and records the call count.
  class StubClient
    attr_reader :calls

    def initialize(response)
      @response = response
      @calls = 0
    end

    def aggregate_pipeline(_table, _pipeline, **_opts)
      @calls += 1
      @response
    end
  end

  def query_with(response)
    query = Parse::Query.new("Song")
    client = StubClient.new(response)
    query.define_singleton_method(:client) { client }
    [query, client]
  end

  def error_response
    Parse::Response.new({ "code" => 102, "error" => "Invalid aggregate stage" })
  end

  def empty_response
    Parse::Response.new([])
  end

  def malformed_response
    Parse::Response.new({ "unexpected" => true })
  end

  def date_rows_response
    Parse::Response.new([
      { "objectId" => { "year" => 2026, "month" => 12, "day" => 1 }, "count" => 3 },
    ])
  end

  # ---- group_by_date ---------------------------------------------------------

  def test_group_by_date_default_returns_empty_hash_on_error
    query, = query_with(error_response)
    assert_equal({}, query.group_by_date(:created_at, :day).count)
  end

  def test_group_by_date_raise_on_error_raises_parse_error_with_code
    query, = query_with(error_response)
    err = assert_raises(Parse::Error) do
      query.group_by_date(:created_at, :day, raise_on_error: true).count
    end
    assert_equal 102, err.code
    assert_includes err.message, "Invalid aggregate stage"
  end

  def test_group_by_date_raise_on_error_returns_empty_hash_when_no_rows
    query, = query_with(empty_response)
    assert_equal({}, query.group_by_date(:created_at, :day, raise_on_error: true).count)
  end

  def test_group_by_date_raise_on_error_returns_counts_on_success
    query, = query_with(date_rows_response)
    result = query.group_by_date(:created_at, :day, raise_on_error: true).count
    assert_equal({ "2026-12-01" => 3 }, result)
  end

  def test_group_by_date_raise_on_error_raises_on_malformed_result
    query, = query_with(malformed_response)
    assert_raises(Parse::Error::ProtocolError) do
      query.group_by_date(:created_at, :day, raise_on_error: true).count
    end
  end

  def test_group_by_date_default_returns_empty_hash_on_malformed_result
    query, = query_with(malformed_response)
    assert_equal({}, query.group_by_date(:created_at, :day).count)
  end

  def test_group_by_date_raise_on_error_applies_to_every_terminal
    %i[sum average min max].each do |op|
      query, = query_with(error_response)
      gbd = query.group_by_date(:created_at, :day, raise_on_error: true)
      assert_raises(Parse::Error, "#{op} should raise") { gbd.public_send(op, :plays) }
    end
  end

  def test_group_by_date_raise_on_error_with_sortable
    query, = query_with(error_response)
    assert_raises(Parse::Error) do
      query.group_by_date(:created_at, :day, sortable: true, raise_on_error: true).count
    end
  end

  def test_group_by_date_raise_on_error_via_model_class_method
    query, = query_with(error_response)
    Parse::Object.stub(:query, query) do
      assert_raises(Parse::Error) do
        Parse::Object.group_by_date(:created_at, :day, raise_on_error: true).count
      end
    end
  end

  # ---- group_by --------------------------------------------------------------

  def test_group_by_default_returns_empty_hash_on_error
    query, = query_with(error_response)
    assert_equal({}, query.group_by(:artist).count)
  end

  def test_group_by_raise_on_error_raises_parse_error_with_code
    query, = query_with(error_response)
    err = assert_raises(Parse::Error) do
      query.group_by(:artist, raise_on_error: true).count
    end
    assert_equal 102, err.code
  end

  def test_group_by_raise_on_error_returns_empty_hash_when_no_rows
    query, = query_with(empty_response)
    assert_equal({}, query.group_by(:artist, raise_on_error: true).count)
  end

  def test_group_by_raise_on_error_returns_counts_on_success
    query, = query_with(Parse::Response.new([{ "objectId" => "Miles", "count" => 2 }]))
    assert_equal({ "Miles" => 2 }, query.group_by(:artist, raise_on_error: true).count)
  end

  def test_group_by_raise_on_error_raises_on_malformed_result
    query, = query_with(malformed_response)
    assert_raises(Parse::Error::ProtocolError) do
      query.group_by(:artist, raise_on_error: true).count
    end
  end

  def test_group_by_raise_on_error_with_sortable
    query, = query_with(error_response)
    assert_raises(Parse::Error) do
      query.group_by(:artist, sortable: true, raise_on_error: true).sum(:plays)
    end
  end

  def test_group_by_default_logs_warning_on_error
    query, = query_with(error_response)
    logged = []
    logger = Object.new
    logger.define_singleton_method(:warn) { |msg| logged << msg }
    Parse.stub(:logger, logger) do
      assert_equal({}, query.group_by(:artist).count)
    end
    assert_equal 1, logged.size
    assert_includes logged.first, "[Parse::Aggregation] aggregate failed"
    assert_includes logged.first, "code=102"
  end

  def test_group_by_limit_zero_short_circuits_before_request
    query, client = query_with(error_response)
    query.limit(0)
    assert_equal({}, query.group_by(:artist, raise_on_error: true).count)
    assert_equal 0, client.calls
  end

  # ---- Query#aggregate / Aggregation -----------------------------------------

  def test_aggregate_default_reads_as_empty_on_error
    query, = query_with(error_response)
    agg = query.aggregate([{ "$group" => { "_id" => "$artist" } }])
    assert_equal [], agg.results
    assert_equal [], agg.raw
    assert_equal 0, agg.count
  end

  def test_aggregate_raise_on_error_raises_from_every_reader
    %i[results raw count result_pointers first].each do |reader|
      query, = query_with(error_response)
      agg = query.aggregate([{ "$group" => { "_id" => "$artist" } }], raise_on_error: true)
      err = assert_raises(Parse::Error, "#{reader} should raise") { agg.public_send(reader) }
      assert_equal 102, err.code
    end
  end

  def test_aggregate_raise_on_error_does_not_cache_failure
    query, client = query_with(error_response)
    agg = query.aggregate([{ "$group" => { "_id" => "$artist" } }], raise_on_error: true)
    assert_raises(Parse::Error) { agg.raw }
    assert_raises(Parse::Error) { agg.raw }
    assert_equal 2, client.calls
  end

  def test_aggregate_raise_on_error_raises_on_malformed_result
    query, = query_with(malformed_response)
    agg = query.aggregate([{ "$group" => { "_id" => "$artist" } }], raise_on_error: true)
    assert_raises(Parse::Error::ProtocolError) { agg.results }
  end

  def test_aggregate_from_query_forwards_raise_on_error
    query, = query_with(error_response)
    assert_raises(Parse::Error) { query.aggregate_from_query([], raise_on_error: true).results }
  end

  def test_with_stages_keeps_routing_and_options
    query, = query_with(error_response)
    agg = Parse::Aggregation.new(query, [{ "$match" => {} }], mongo_direct: true,
                                                                     allow_internal_fields: true,
                                                                     raise_on_error: true)
    derived = agg.with_stages({ "$limit" => 5 })
    assert derived.mongo_direct, "with_stages must keep mongo_direct routing"
    assert_equal true, derived.instance_variable_get(:@allow_internal_fields)
    assert_equal true, derived.instance_variable_get(:@raise_on_error)
    assert_equal [{ "$match" => {} }, { "$limit" => 5 }], derived.pipeline
  end

  def test_appended_stages_may_not_reference_internal_fields
    query, = query_with(empty_response)
    agg = Parse::Aggregation.new(query, [], allow_internal_fields: true)
    stage = { "$project" => { "_rperm" => 1 } }
    assert_raises(ArgumentError) { agg.with_stages(stage) }
    assert_raises(ArgumentError) { agg.add_stages(stage) }
    assert_raises(ArgumentError) { agg.add_stages({ "$match" => { "$where" => "1" } }) }
  end

  # ---- scalar helpers ----------------------------------------------------------

  def test_scalar_helpers_default_read_as_empty_on_error
    { sum: nil, average: nil, min: nil, max: nil }.each do |op, expected|
      query, = query_with(error_response)
      assert_nil query.public_send(op, :plays), "#{op} default should return #{expected.inspect}"
    end
    query, = query_with(error_response)
    assert_equal 0, query.count_distinct(:artist)
    query, = query_with(error_response)
    assert_equal [], query.distinct(:artist)
  end

  def test_scalar_helpers_raise_on_error
    %i[sum average min max].each do |op|
      query, = query_with(error_response)
      assert_raises(Parse::Error, "#{op} should raise") { query.public_send(op, :plays, raise_on_error: true) }
    end
    query, = query_with(error_response)
    assert_raises(Parse::Error) { query.count_distinct(:artist, raise_on_error: true) }
    query, = query_with(error_response)
    assert_raises(Parse::Error) { query.distinct(:artist, raise_on_error: true) }
    query, = query_with(error_response)
    assert_raises(Parse::Error) { query.distinct_pointers(:artist, raise_on_error: true) }
    query, = query_with(error_response)
    assert_raises(Parse::Error) { query.distinct_objects(:artist, raise_on_error: true) }
  end

  def test_scalar_helpers_return_values_on_success
    query, = query_with(Parse::Response.new([{ "_id" => nil, "total" => 42 }]))
    assert_equal 42, query.sum(:plays, raise_on_error: true)
    query, = query_with(empty_response)
    assert_nil query.max(:plays, raise_on_error: true)
  end

  # ---- count -------------------------------------------------------------------

  def test_count_rest_endpoint_raise_on_error
    query = Parse::Query.new("Song")
    client = Object.new
    response = error_response
    client.define_singleton_method(:find_objects) { |*_a, **_k| response }
    query.define_singleton_method(:client) { client }
    before = query.instance_variable_get(:@count)
    assert_equal 0, query.count, "a failed count must not read as one row"
    assert_raises(Parse::Error) { query.count(raise_on_error: true) }
    assert_equal before, query.instance_variable_get(:@count), "count flag restored"
  end

  # ---- query-level option ------------------------------------------------------

  # Client stub for REST finds: returns the queued responses in order.
  class FindClient
    attr_reader :calls

    def initialize(*responses)
      @responses = responses
      @calls = 0
    end

    def find_objects(*_args, **_opts)
      @calls += 1
      @responses.shift || Parse::Response.new({ "results" => [] })
    end
  end

  def find_query_with(*responses, constraints: {})
    query = Parse::Query.new("Song", constraints)
    client = FindClient.new(*responses)
    query.define_singleton_method(:client) { client }
    [query, client]
  end

  def test_raise_on_error_constraint_is_a_query_option_not_a_field
    query = Parse::Query.new("Song", :plays.gt => 1, raise_on_error: true)
    assert_equal true, query.raise_on_error
    refute_includes query.compile_where.keys.map(&:to_s), "raise_on_error"
    assert_equal false, Parse::Query.new("Song").raise_on_error
  end

  def test_query_level_option_applies_to_aggregation_helpers
    query, = query_with(error_response)
    query.raise_on_error = true
    assert_raises(Parse::Error) { query.count_distinct(:artist) }
    query, = query_with(error_response)
    query.conditions(raise_on_error: true)
    assert_raises(Parse::Error) { query.group_by_date(:created_at, :day).count }
    query, = query_with(error_response)
    query.raise_on_error = true
    assert_raises(Parse::Error) { query.sum(:plays) }
  end

  def test_helper_argument_overrides_query_level_option
    query, = query_with(error_response)
    query.raise_on_error = true
    assert_equal 0, query.count_distinct(:artist, raise_on_error: false)
  end

  def test_model_count_distinct_takes_raise_on_error_with_constraints
    query, = query_with(error_response)
    captured = nil
    Parse::Object.stub(:query, ->(c = {}) { captured = c; query.conditions(c) }) do
      assert_raises(Parse::Error) do
        Parse::Object.count_distinct(:artist, :plays.gt => 1, raise_on_error: true)
      end
    end
    assert_equal true, captured[:raise_on_error]
    refute_includes query.compile_where.keys.map(&:to_s), "raise_on_error"
  end

  def test_model_distinct_default_still_returns_empty
    query, = query_with(error_response)
    Parse::Object.stub(:query, ->(c = {}) { query.conditions(c) }) do
      assert_equal [], Parse::Object.distinct(:artist, :plays.gt => 1)
    end
  end

  def test_results_default_returns_empty_on_error
    query, = find_query_with(error_response, constraints: { limit: 10 })
    assert_equal [], query.results
  end

  def test_results_raise_on_error_raises
    query, = find_query_with(error_response, constraints: { limit: 10 })
    err = assert_raises(Parse::Error) { query.results(raise_on_error: true) }
    assert_equal 102, err.code
    query, = find_query_with(error_response, constraints: { limit: 10, raise_on_error: true })
    assert_raises(Parse::Error) { query.raw }
  end

  def test_results_raise_on_error_raises_on_failed_page_instead_of_truncating
    page = Parse::Response.new({ "results" => Array.new(100) { |i| { "objectId" => "id#{i}" } } })
    query, = find_query_with(page, error_response, constraints: { limit: :max })
    assert_equal 100, query.raw.size, "default mode keeps the old truncating behavior"
    query, client = find_query_with(page, error_response, constraints: { limit: :max })
    assert_raises(Parse::Error) { query.raw(raise_on_error: true) }
    assert_equal 2, client.calls
  end

  def test_first_and_all_accept_raise_on_error
    query, = find_query_with(error_response)
    assert_raises(Parse::Error) { query.first(raise_on_error: true) }
    assert_equal false, query.raise_on_error, "first restores the query state"
    query, = find_query_with(error_response)
    assert_nil query.first
    query, = find_query_with(error_response)
    assert_raises(Parse::Error) { query.all(limit: 5, raise_on_error: true) }
  end

  def test_count_uses_query_level_option
    query = Parse::Query.new("Song", raise_on_error: true)
    client = Object.new
    response = error_response
    client.define_singleton_method(:find_objects) { |*_a, **_k| response }
    query.define_singleton_method(:client) { client }
    assert_raises(Parse::Error) { query.count }
  end

  # ---- review follow-ups ---------------------------------------------------------

  def gateway_failure
    r = Parse::Response.new
    r.code = 502
    r.error = "Bad Gateway"
    r
  end

  def test_count_returns_zero_for_gateway_failure
    query = Parse::Query.new("Song")
    client = Object.new
    response = gateway_failure
    client.define_singleton_method(:find_objects) { |*_a, **_k| response }
    query.define_singleton_method(:client) { client }
    assert_equal 0, query.count
    err = assert_raises(Parse::Error) { query.count(raise_on_error: true) }
    assert_equal 502, err.code
  end

  def test_string_false_is_false
    assert_equal false, Parse::Query.new("Song", "raise_on_error" => "false").raise_on_error
    assert_equal true, Parse::Query.new("Song", "raise_on_error" => "true").raise_on_error
    assert_equal false, Parse::Query.new("Song", raise_on_error: nil).raise_on_error
  end

  def test_aggregate_from_query_refuses_internal_fields_in_caller_stages
    query, = query_with(empty_response)
    assert_raises(ArgumentError) { query.aggregate_from_query([{ "$project" => { "_rperm" => 1 } }]) }
  end

  def test_failed_pipeline_results_are_not_cached
    query, client = query_with(error_response)
    query.define_singleton_method(:requires_aggregation_pipeline?) { true }
    query.define_singleton_method(:build_aggregation_pipeline) { [[{ "$match" => {} }], false] }
    assert_equal [], query.results
    assert_raises(Parse::Error) { query.results(raise_on_error: true) }
    assert_equal 2, client.calls
  end

  def test_pipeline_count_raises_on_malformed_result
    query, = query_with(malformed_response)
    query.define_singleton_method(:requires_aggregation_pipeline?) { true }
    query.define_singleton_method(:build_aggregation_pipeline) { [[{ "$match" => {} }], false] }
    assert_equal 0, query.count
    assert_raises(Parse::Error::ProtocolError) { query.count(raise_on_error: true) }
  end

  def test_scoped_pipeline_with_explicit_mongo_direct_false_fails_closed
    query, client = query_with(empty_response)
    query.define_singleton_method(:requires_aggregation_pipeline?) { true }
    query.define_singleton_method(:build_aggregation_pipeline) { [[{ "$match" => {} }], false] }
    query.define_singleton_method(:distinct_query_is_scoped?) { true }
    query.instance_variable_set(:@acl_query_mongo_direct, false)
    Parse::MongoDB.stub(:enabled?, false) do
      assert_raises(StandardError) { query.results }
      assert_raises(StandardError) { query.count }
    end
    assert_equal 0, client.calls, "a scoped pipeline must not reach REST /aggregate"
  end

  def test_failed_page_partial_results_are_not_cached
    page = Parse::Response.new({ "results" => Array.new(100) { |i| { "objectId" => "id#{i}" } } })
    query, client = find_query_with(page, error_response, error_response, constraints: { limit: :max })
    assert_equal 100, query.raw.size, "default mode returns the partial set"
    err = assert_raises(Parse::Error) { query.raw(raise_on_error: true) }
    assert_equal 102, err.code
    assert_equal 3, client.calls, "the partial set was not served from cache"
  end

  def test_distinct_objects_forwards_raise_on_error_to_the_fetch
    query, = query_with(empty_response)
    query.define_singleton_method(:distinct) { |*_a, **_k| [Parse::Pointer.new("Song", "a1")] }
    captured = nil
    klass = Object.new
    klass.define_singleton_method(:all) { |constraints| captured = constraints; [] }
    Parse::Model.stub(:find_class, klass) do
      query.distinct_objects(:artist, raise_on_error: true)
    end
    assert_equal true, captured[:raise_on_error]
    query.raise_on_error = true
    Parse::Model.stub(:find_class, klass) { query.distinct_objects(:artist) }
    assert_equal true, captured[:raise_on_error], "query-level option reaches the fetch"
  end

  def test_response_count_is_zero_for_every_failed_response
    assert_equal 0, Parse::Response.error_response(1, "m").count
    assert_equal 0, Parse::Response.new({ "code" => 102, "error" => "bad" }).count
    gateway = Parse::Response.new
    gateway.code = 502
    gateway.error = "Bad Gateway"
    assert_equal 0, gateway.count
  end

  def test_response_success_entry_with_code_column_counts_one
    entry = Parse::Response.success_entry({ "objectId" => "a", "code" => "X1", "error" => "none" })
    assert entry.success?
    assert_equal 1, entry.count
    assert_equal 7, Parse::Response.new({ "results" => [1, 2], "count" => 7 }).count
  end

  # Client stub that returns queued aggregate responses in order.
  class SequenceClient
    attr_reader :calls

    def initialize(*responses)
      @responses = responses
      @calls = 0
    end

    def aggregate_pipeline(_table, _pipeline, **_opts)
      @calls += 1
      @responses.length > 1 ? @responses.shift : @responses.first
    end
  end

  def pipeline_query_with(*responses)
    query = Parse::Query.new("Song")
    client = SequenceClient.new(*responses)
    query.define_singleton_method(:client) { client }
    query.define_singleton_method(:requires_aggregation_pipeline?) { true }
    query.define_singleton_method(:build_aggregation_pipeline) { [[{ "$match" => {} }], false] }
    [query, client]
  end

  def test_malformed_pipeline_result_is_not_cached_on_the_query
    query, client = pipeline_query_with(malformed_response)
    assert_equal [], query.results
    assert_raises(Parse::Error::ProtocolError) { query.results(raise_on_error: true) }
    assert_equal 2, client.calls
  end

  def test_aggregation_retries_after_protocol_error
    good = Parse::Response.new([{ "_id" => "Miles", "count" => 2 }])
    query, client = query_with(nil)
    seq = SequenceClient.new(malformed_response, good)
    query.define_singleton_method(:client) { seq }
    agg = query.aggregate([{ "$group" => { "_id" => "$artist" } }], raise_on_error: true)
    assert_raises(Parse::Error::ProtocolError) { agg.raw }
    assert_equal [{ "_id" => "Miles", "count" => 2 }], agg.raw, "recovered response is read"
    assert_equal 2, seq.calls
    agg.raw
    assert_equal 2, seq.calls, "a good response is cached"
    assert_equal 0, client.calls
  end

  def test_malformed_default_mode_is_not_cached_on_the_aggregation
    query, = query_with(nil)
    seq = SequenceClient.new(malformed_response, Parse::Response.new([{ "_id" => 1 }]))
    query.define_singleton_method(:client) { seq }
    agg = query.aggregate([{ "$match" => {} }])
    assert_equal [], agg.raw
    assert agg.malformed?
    refute agg.failed?
    assert_equal [{ "_id" => 1 }], agg.raw
    refute agg.malformed?
  end
end
