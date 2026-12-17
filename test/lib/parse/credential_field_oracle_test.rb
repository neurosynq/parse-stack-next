# encoding: UTF-8
# frozen_string_literal: true

require_relative "../../test_helper"

# Unit tests for the credential-field oracle guards:
#
# - The agent constraint translator refuses the REST names `sessionToken`
#   and `authData` (and their snake_case and dot-notation forms) in where:
#   and order:, matching Parse Server 9.12.0's fix for GHSA-9v83-v857-2xf8 on
#   servers that predate it.
# - The mongo-direct aggregate path refuses `$text` and `textScore` for a
#   non-master scope, since a text index can cover fields the scope cannot
#   read (the GHSA-cv64-vhp5-qhhv leak).
class CredentialFieldOracleTest < Minitest::Test
  Translator = Parse::Agent::ConstraintTranslator

  def assert_denied(where)
    err = assert_raises(Translator::ConstraintSecurityError) { Translator.translate(where) }
    assert_equal :denied_internal_field, err.reason if err.respond_to?(:reason)
  end

  def test_where_refuses_rest_credential_names
    assert_denied("sessionToken" => { "$regex" => "^r:a" })
    assert_denied("authData" => { "$exists" => true })
    assert_denied("authData.anonymous.id" => { "$regex" => "^a" })
    assert_denied("session_token" => { "$regex" => "^r:a" })
    assert_denied("auth_data.facebook.id" => "123")
  end

  def test_where_refuses_rest_credential_names_inside_or
    assert_denied("$or" => [{ "title" => "x" }, { "sessionToken" => { "$regex" => "^r" } }])
  end

  def test_where_still_refuses_storage_names
    assert_denied("_session_token" => "x")
    assert_denied("_auth_data_facebook" => { "$exists" => true })
  end

  def test_ordinary_fields_are_allowed
    result = Translator.translate("title" => "x", "session_count" => { "$gt" => 1 }, "author.name" => "y")
    assert_equal "x", result["title"]
    assert_includes result.keys, "sessionCount"
  end

  def test_order_refuses_credential_fields
    names = Parse::Agent::Tools.order_field_names("-sessionToken,title")
    assert_raises(Translator::ConstraintSecurityError) { Translator.assert_order_fields_permitted!(names) }
    names = Parse::Agent::Tools.order_field_names(["authData.anonymous.id"])
    assert_raises(Translator::ConstraintSecurityError) { Translator.assert_order_fields_permitted!(names) }
    assert_nil Translator.assert_order_fields_permitted!(Parse::Agent::Tools.order_field_names("-createdAt,title"))
  end

  def test_scoped_text_search_is_refused
    refuse = ->(pipeline) { Parse::MongoDB.send(:refuse_scoped_text_search!, pipeline) }
    assert_raises(Parse::MongoDB::DeniedOperator) do
      refuse.call([{ "$match" => { "$text" => { "$search" => "secret" } } }])
    end
    assert_raises(Parse::MongoDB::DeniedOperator) do
      refuse.call([{ "$lookup" => { "from" => "Post", "as" => "p",
                                    "pipeline" => [{ "$match" => { "$text" => { "$search" => "x" } } }] } }])
    end
    assert_raises(Parse::MongoDB::DeniedOperator) do
      refuse.call([{ "$project" => { "score" => { "$meta" => "textScore" } } }])
    end
    assert_nil refuse.call([{ "$match" => { "title" => "text" } }, { "$project" => { "text" => 1 } }])
    assert_nil refuse.call([{ "$search" => { "text" => { "query" => "x", "path" => "title" } } }])
  end

  def test_order_check_covers_p_prefix_and_wire_names
    %w[_p_sessionToken -_p_sessionToken _p_authData.anonymous.id _p__session_token _p_SessionToken].each do |order|
      wire = Parse::Agent::Tools.wire_order("_User", order)
      assert_raises(Translator::ConstraintSecurityError, "#{order} -> #{wire}") do
        Translator.assert_order_fields_permitted!(Parse::Agent::Tools.order_field_names(wire))
      end
    end
  end

  def test_where_refuses_p_prefixed_credential_names
    assert_denied("_p_sessionToken" => "x")
    assert_denied("_p_authData.anonymous.id" => "x")
  end

  def test_select_key_is_checked
    where = { "objectId" => { "$select" => { "query" => { "className" => "_User", "where" => {} },
                                             "key" => "sessionToken" } } }
    Parse::Agent::Tools.stub(:assert_class_accessible!, nil) do
      assert_raises(Translator::ConstraintSecurityError) { Translator.translate(where) }
    end
  end

  ScopedAgent = Struct.new(:requires_mongo_direct, :client_mode) do
    def requires_mongo_direct? = requires_mongo_direct
    def client_mode? = client_mode
  end

  def test_text_refused_for_scoped_and_client_mode_agents
    where = { "$text" => { "$search" => "x" } }
    [ScopedAgent.new(true, false), ScopedAgent.new(false, true)].each do |agent|
      err = assert_raises(Translator::ConstraintSecurityError) { Translator.translate(where, agent) }
      assert_includes err.message, "$text"
    end
    nested = { "title" => { "$text" => { "$search" => "x" } } }
    assert_raises(Translator::ConstraintSecurityError) { Translator.translate(nested, ScopedAgent.new(true, false)) }
  end

  def test_text_allowed_for_master_agent_and_no_agent
    where = { "$text" => { "$search" => "x" } }
    refute_nil Translator.translate(where, ScopedAgent.new(false, false))
    refute_nil Translator.translate(where)
  end
end
