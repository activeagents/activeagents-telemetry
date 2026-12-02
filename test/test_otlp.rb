# frozen_string_literal: true

require "test_helper"
require "json"
require "stringio"
require "zlib"

# The fixtures are request bodies sent by the reference OpenTelemetry Python
# SDK (see test/fixtures/otlp/generate.py): an HTTP request span, a database
# span, and under them an agent invocation with two model calls and two tool
# calls, one of which fails.
module OTLPTestHelpers
  OTLP = ActiveAgents::Telemetry::OTLP
  FIXTURES = File.expand_path("fixtures/otlp", __dir__)

  TRACE_ID = "5b8efff798038103d269b633813fc60c"
  AGENT = "eee19b7ec3c1b103"
  FIRST_CHAT = "eee19b7ec3c1b104"
  LOOKUP = "eee19b7ec3c1b105"
  REFUND = "eee19b7ec3c1b106"
  SECOND_CHAT = "eee19b7ec3c1b107"

  def fixture(name)
    File.binread(File.join(FIXTURES, name))
  end

  def batch(**options)
    OTLP.decode(fixture("batch.bin.gz"), content_encoding: "gzip", **options)
  end

  def span(trace, id)
    trace["spans"].find { |candidate| candidate["span_id"] == id }
  end

  def string_attr(key, value)
    { "key" => key, "value" => { "stringValue" => value } }
  end

  def int_attr(key, value)
    { "key" => key, "value" => { "intValue" => value.to_s } }
  end

  # A minimal OTLP/JSON span. Times are nanoseconds since the epoch.
  def json_span(id, parent: nil, name: "chat m", attributes: [], start: 1_700_000_000_000_000_000, length: 1_000_000, status: nil)
    {
      "traceId" => TRACE_ID, "spanId" => id, "parentSpanId" => parent, "name" => name,
      "startTimeUnixNano" => start.to_s, "endTimeUnixNano" => (start + length).to_s,
      "attributes" => attributes, "status" => status
    }.compact
  end

  def json_request(*spans, resource: [ string_attr("service.name", "svc") ])
    { "resourceSpans" => [ { "resource" => { "attributes" => resource }, "scopeSpans" => [ { "scope" => { "name" => "test" }, "spans" => spans } ] } ] }
  end

  def chat_attributes(input: 10, output: 5)
    [ string_attr("gen_ai.operation.name", "chat"), string_attr("gen_ai.request.model", "m"),
      int_attr("gen_ai.usage.input_tokens", input), int_attr("gen_ai.usage.output_tokens", output) ]
  end
end

class TestOTLPDecodeProtobuf < Minitest::Test
  include OTLPTestHelpers

  def test_decodes_a_gzipped_batch_from_a_real_sdk
    result = batch

    assert_equal 7, result.span_count
    assert_equal 2, result.dropped_span_count, "the HTTP and database spans are not GenAI spans"
    assert_equal({ "name" => "opentelemetry", "version" => result.sdk["version"], "language" => "python", "protocol" => "otlp" }, result.sdk)
    assert_equal 1, result.traces.size

    trace = result.traces.first
    assert_equal TRACE_ID, trace["trace_id"]
    assert_equal "support-api", trace["service_name"]
    assert_equal "staging", trace["environment"]
    assert_equal "2.4.1", trace["resource_attributes"]["service.version"]
    assert_equal "otlp", trace["format"]
    assert_equal trace["spans"].map { |s| s["end_time"] }.max, trace["timestamp"]
  end

  def test_spans_take_native_types_and_keep_their_tree
    trace = batch.traces.first

    assert_equal [ AGENT, FIRST_CHAT, LOOKUP, REFUND, SECOND_CHAT ], trace["spans"].map { |s| s["span_id"] }
    assert_equal %w[root llm tool tool llm], trace["spans"].map { |s| s["type"] }
    # The agent span's own parent (the HTTP span) was dropped, so it is the root.
    assert_nil span(trace, AGENT)["parent_span_id"]
    assert_equal [ AGENT ] * 4, trace["spans"].drop(1).map { |s| s["parent_span_id"] }
    assert_equal "SupportAgent", span(trace, AGENT)["attributes"]["agent.class"]
  end

  def test_model_spans_carry_the_attributes_the_dashboard_reads
    chat = span(batch.traces.first, FIRST_CHAT)
    attributes = chat["attributes"]

    assert_equal "openai", attributes["llm.provider"]
    assert_equal "gpt-4o-2024-08-06", attributes["llm.model"], "the model that served the request"
    assert_equal "tool_calls", attributes["llm.finish_reason"]
    assert_equal "You help customers.", attributes["llm.instructions"]
    assert_equal [ { "role" => "user", "content" => "Where is order 81?" } ], JSON.parse(attributes["prompt.input.messages"])
    refute attributes.key?("llm.output.message"), "a turn that only called a tool has no text"
    # Every original attribute is still there, with its type.
    assert_equal "gpt-4o", attributes["gen_ai.request.model"]
    assert_in_delta 0.2, attributes["gen_ai.request.temperature"]
    assert_equal false, attributes["gen_ai.request.stream"]
    assert_equal [ "tool_calls" ], attributes["gen_ai.response.finish_reasons"]
    assert_equal "opentelemetry.instrumentation.openai_v2", attributes["otel.scope.name"]

    assert_equal "Order 81 has shipped.", span(batch.traces.first, SECOND_CHAT)["attributes"]["llm.output.message"]
  end

  def test_reasoning_tokens_are_taken_out_of_output
    chat = span(batch.traces.first, FIRST_CHAT)

    # gen_ai.usage.output_tokens (40) includes the 15 reasoning tokens.
    assert_equal({ "input" => 120, "output" => 25, "thinking" => 15, "total" => 160 }, chat["tokens"])
  end

  def test_usage_repeated_on_an_agent_span_is_not_counted
    trace = batch.traces.first

    assert_equal 251, span(trace, AGENT)["attributes"]["gen_ai.usage.input_tokens"] + span(trace, AGENT)["attributes"]["gen_ai.usage.output_tokens"]
    assert_equal 0, span(trace, AGENT)["tokens"]["total"]
    assert_equal 251, trace["spans"].sum { |s| s["tokens"]["total"] }
  end

  def test_tool_spans
    lookup = span(batch.traces.first, LOOKUP)

    assert_equal "lookup_order", lookup["attributes"]["tool.name"]
    assert_equal "call_1", lookup["attributes"]["tool.call_id"]
    assert_equal({ "id" => 81 }, JSON.parse(lookup["attributes"]["tool.arguments"]))
    assert_equal({ "status" => "shipped" }, JSON.parse(lookup["attributes"]["tool.result"]))
    assert_equal "OK", lookup["status"], "an unset OTel status is a finished, successful span"
  end

  def test_failed_spans_report_the_error
    refund = span(batch.traces.first, REFUND)

    assert_equal "ERROR", refund["status"]
    assert_equal "refunds need approval", refund["status_message"]
    assert_equal "refunds need approval", refund["attributes"]["error.message"]
    assert_equal "PermissionError", refund["attributes"]["error.type"]
    assert_equal "exception", refund["events"].first["name"]
    assert_match(/\A\d{4}-\d\d-\d\dT/, refund["events"].first["timestamp"])
  end

  def test_timing
    chat = span(batch.traces.first, REFUND)

    assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}\+00:00\z/, chat["start_time"])
    assert_operator chat["duration_ms"], :>=, 0
    assert_operator Time.iso8601(chat["end_time"]), :>=, Time.iso8601(chat["start_time"])
  end

  def test_every_span_is_kept_on_request
    trace = batch(gen_ai_only: false).traces.first

    assert_equal 7, trace["spans"].size
    assert_equal [ "POST /support" ], trace["spans"].select { |s| s["parent_span_id"].nil? }.map { |s| s["name"] }
    assert_equal %w[span span root llm tool tool llm], trace["spans"].map { |s| s["type"] }
  end

  def test_a_batch_with_no_genai_spans_yields_no_traces
    result = OTLP.decode(fixture("streamed_0.bin"))

    assert_empty result.traces
    assert_equal 1, result.dropped_span_count
  end
end

# A real exporter sends spans as they end, so one trace arrives over several
# requests and a parent arrives after its children.
class TestOTLPStreamedTrace < Minitest::Test
  include OTLPTestHelpers

  def requests
    (0..6).map { |index| OTLP.decode(fixture("streamed_#{index}.bin")).traces }
  end

  def test_requests_arrive_children_first
    arrived = requests.map { |traces| traces.flat_map { |t| t["spans"].map { |s| s["span_id"] } } }

    assert_equal [ [], [ FIRST_CHAT ], [ LOOKUP ], [ REFUND ], [ SECOND_CHAT ], [ AGENT ], [] ], arrived
  end

  def test_merging_each_request_ends_at_the_same_trace_as_one_batch
    stored = nil
    steps = []

    requests.flatten.each do |trace|
      stored = stored ? OTLP::Assembler.merge(stored, trace["spans"]) : trace
      steps << stored["spans"].map { |s| [ s["span_id"], s["parent_span_id"] ] }
    end

    # One span: it is the root for now.
    assert_equal [ [ FIRST_CHAT, nil ] ], steps[0]
    # Several spans whose parent has not arrived: a stand-in root holds them.
    synthetic = TRACE_ID[0, 16]
    assert_equal [ [ synthetic, nil ], [ FIRST_CHAT, synthetic ], [ LOOKUP, synthetic ] ], steps[1]
    assert_equal 5, steps[3].size
    # The agent span arrives last and takes the stand-in's place.
    expected = batch.traces.first["spans"].map { |s| [ s["span_id"], s["parent_span_id"] ] }
    assert_equal expected, steps[4]
    assert_equal batch.traces.first["spans"].map { |s| s["tokens"] }, stored["spans"].map { |s| s["tokens"] }
  end

  def test_the_stand_in_root_summarises_what_it_holds
    partial = requests.flatten.first(3).reduce { |stored, trace| OTLP::Assembler.merge(stored, trace["spans"]) }
    root = partial["spans"].first

    assert_equal "root", root["type"]
    assert_equal "support-api", root["name"]
    assert_equal true, root["attributes"]["otel.synthetic_root"]
    assert_equal "ERROR", root["status"], "one of its spans failed"
    assert_equal "refunds need approval", root["attributes"]["error.message"]
    assert_equal partial["spans"].drop(1).map { |s| s["start_time"] }.min, root["start_time"]
    assert_equal partial["spans"].drop(1).map { |s| s["end_time"] }.max, root["end_time"]
    assert_equal 0, root["tokens"]["total"]
    assert_equal partial["spans"].map { |s| s["end_time"] }.max, partial["timestamp"]
  end

  def test_a_span_delivered_twice_is_stored_once
    trace = batch.traces.first
    again = OTLP::Assembler.merge(trace, batch.traces.first["spans"])

    assert_equal trace["spans"], again["spans"]
  end

  def test_assembly_accepts_what_a_json_column_returns
    trace = batch.traces.first
    reloaded = JSON.parse(JSON.generate(trace))

    assert_equal trace["spans"], OTLP::Assembler.assemble(reloaded)["spans"]
  end
end

class TestOTLPDecodeJSON < Minitest::Test
  include OTLPTestHelpers

  def decode(request)
    OTLP.decode(JSON.generate(request), content_type: "application/json; charset=utf-8")
  end

  def test_json_requests
    request = json_request(
      json_span("aaaaaaaaaaaaaaa1", name: "chat m", attributes: chat_attributes + [
        { "key" => "gen_ai.response.finish_reasons", "value" => { "arrayValue" => { "values" => [ { "stringValue" => "stop" } ] } } },
        { "key" => "gen_ai.input.messages", "value" => { "arrayValue" => { "values" => [ { "kvlistValue" => { "values" => [
          string_attr("role", "user"),
          { "key" => "parts", "value" => { "arrayValue" => { "values" => [ { "kvlistValue" => { "values" => [ string_attr("type", "text"), string_attr("content", "hi") ] } } ] } } }
        ] } } ] } } }
      ], status: { "code" => "STATUS_CODE_ERROR", "message" => "rate limited" })
    )
    trace = decode(request).traces.first
    chat = trace["spans"].first

    assert_equal "svc", trace["service_name"]
    assert_equal "llm", chat["type"]
    assert_equal({ "input" => 10, "output" => 5, "thinking" => 0, "total" => 15 }, chat["tokens"])
    assert_equal "stop", chat["attributes"]["llm.finish_reason"]
    assert_equal [ { "role" => "user", "content" => "hi" } ], JSON.parse(chat["attributes"]["prompt.input.messages"])
    assert_equal "ERROR", chat["status"]
    assert_equal "rate limited", chat["attributes"]["error.message"]
    assert_equal 1.0, chat["duration_ms"]
  end

  def test_snake_case_field_names_are_accepted
    request = { "resource_spans" => [ { "scope_spans" => [ { "spans" => [ {
      "trace_id" => TRACE_ID, "span_id" => "aaaaaaaaaaaaaaa1", "parent_span_id" => "", "name" => "chat m",
      "start_time_unix_nano" => 1_700_000_000_000_000_000, "end_time_unix_nano" => 1_700_000_000_500_000_000,
      "attributes" => chat_attributes
    } ] } ] } ] }
    chat = decode(request).traces.first["spans"].first

    assert_equal 500.0, chat["duration_ms"]
    assert_nil chat["parent_span_id"]
    assert_nil decode(request).traces.first["service_name"]
  end

  def test_older_and_openinference_attribute_names
    request = json_request(
      json_span("aaaaaaaaaaaaaaa1", name: "openai.chat", attributes: [
        string_attr("gen_ai.system", "anthropic"), string_attr("gen_ai.request.model", "claude"),
        int_attr("gen_ai.usage.prompt_tokens", 7), int_attr("gen_ai.usage.completion_tokens", 3),
        string_attr("gen_ai.prompt", "hello"), string_attr("gen_ai.completion", "hi there")
      ]),
      json_span("aaaaaaaaaaaaaaa2", parent: "aaaaaaaaaaaaaaa1", name: "search", attributes: [
        string_attr("openinference.span.kind", "TOOL"), string_attr("input.value", "{\"q\":1}"), string_attr("output.value", "found")
      ])
    )
    chat, tool = decode(request).traces.first["spans"]

    assert_equal "llm", chat["type"]
    assert_equal "anthropic", chat["attributes"]["llm.provider"]
    assert_equal 10, chat["tokens"]["total"]
    assert_equal "hello", chat["attributes"]["llm.prompt"]
    assert_equal "hi there", chat["attributes"]["llm.output.message"]
    assert_equal "tool", tool["type"]
    assert_equal "search", tool["attributes"]["tool.name"]
    assert_equal "{\"q\":1}", tool["attributes"]["tool.arguments"]
    assert_equal "found", tool["attributes"]["tool.result"]
  end

  def test_a_model_span_wrapping_another_gives_up_its_tokens
    request = json_request(
      json_span("aaaaaaaaaaaaaaa1", name: "ChatOpenAI", attributes: chat_attributes),
      json_span("aaaaaaaaaaaaaaa2", parent: "aaaaaaaaaaaaaaa1", attributes: chat_attributes, start: 1_700_000_000_000_100_000, length: 500_000)
    )
    outer, inner = decode(request).traces.first["spans"]

    assert_equal 0, outer["tokens"]["total"]
    assert_equal true, outer["attributes"]["otel.usage.counted_on_child"]
    assert_equal 15, inner["tokens"]["total"]
  end

  def test_spans_of_separate_traces_stay_separate
    other = json_span("bbbbbbbbbbbbbbb1", attributes: chat_attributes).merge("traceId" => "c" * 32)
    traces = decode(json_request(json_span("aaaaaaaaaaaaaaa1", attributes: chat_attributes), other)).traces

    assert_equal [ TRACE_ID, "c" * 32 ], traces.map { |t| t["trace_id"] }
    assert_equal [ 1, 1 ], traces.map { |t| t["spans"].size }
  end

  def test_spans_without_usable_ids_are_skipped
    request = json_request(
      json_span("not-hex", attributes: chat_attributes),
      json_span("0000000000000000", attributes: chat_attributes),
      json_span("aaaaaaaaaaaaaaa1", attributes: chat_attributes)
    )
    result = decode(request)

    assert_equal [ "aaaaaaaaaaaaaaa1" ], result.traces.first["spans"].map { |s| s["span_id"] }
    assert_equal 2, result.dropped_span_count
  end

  def test_an_export_reads_back_as_the_trace_it_was
    trace = ActiveAgents::Telemetry::Trace.new(service_name: "my-app", environment: "production", resource_attributes: { "region" => "us" })
    root = trace.span("SupportAgent.respond", type: "root", attributes: { "agent.class" => "SupportAgent", "agent.action" => "respond" })
    llm = root.add_span("llm.generate", type: "llm", attributes: { "llm.provider" => "openai", "llm.model" => "gpt-4o", "llm.finish_reason" => "stop" })
    llm.set_tokens(input: 42, output: 10, thinking: 4)
    tool = llm.add_span("tool.search", type: "tool", attributes: { "tool.name" => "search", "tool.input.args" => "{}", "depth" => 2, "cached" => true, "tags" => %w[a b] })
    tool.record_error(ArgumentError.new("bad query"))
    [ tool, llm, root ].each(&:finish)
    native = trace.to_h

    exported = OTLP.encode(native, sdk: { "name" => "activeagent", "version" => "1.9.10" })
    spans = exported["resourceSpans"].first["scopeSpans"].first["spans"]
    assert_equal [ "invoke_agent SupportAgent", "chat gpt-4o", "execute_tool search" ], spans.map { |s| s["name"] }
    assert_equal [ 1, 3, 1 ], spans.map { |s| s["kind"] }
    usage = spans[1]["attributes"].to_h { |pair| [ pair["key"], pair["value"] ] }
    assert_equal({ "intValue" => "14" }, usage["gen_ai.usage.output_tokens"], "reasoning tokens are part of output")
    assert_equal({ "intValue" => "4" }, usage["gen_ai.usage.reasoning.output_tokens"])
    assert_equal({ "stringValue" => "openai" }, usage["gen_ai.provider.name"])

    result = decode(exported)
    back = result.traces.first
    assert_equal({ "name" => "activeagent", "version" => "1.9.10", "language" => "ruby", "protocol" => "otlp" }, result.sdk)
    assert_equal "my-app", back["service_name"]
    assert_equal "production", back["environment"]
    assert_equal "us", back["resource_attributes"]["region"]
    %w[span_id parent_span_id name type start_time end_time status tokens].each do |field|
      assert_equal native["spans"].map { |s| s[field] }, back["spans"].map { |s| s[field] }, field
    end
    native["spans"].zip(back["spans"]).each do |before, after|
      before["attributes"].each { |key, value| assert_equal value, after["attributes"][key], key }
    end
  end
end

class TestOTLPBadInput < Minitest::Test
  include OTLPTestHelpers

  def test_truncated_protobuf
    body = Zlib.gunzip(fixture("batch.bin.gz"))

    assert_raises(OTLP::DecodeError) { OTLP.decode(body[0, body.bytesize - 7]) }
  end

  def test_garbage_never_raises_anything_else
    random = Random.new(7)
    200.times do
      body = random.bytes(random.rand(1..300))
      begin
        OTLP.decode(body)
      rescue OTLP::DecodeError
        nil
      end
    end
  end

  def test_invalid_json
    error = assert_raises(OTLP::DecodeError) { OTLP.decode("{nope", content_type: "application/json") }
    assert_match(/invalid JSON/, error.message)
    assert_raises(OTLP::DecodeError) { OTLP.decode("[1]", content_type: "application/json") }
  end

  def test_invalid_gzip
    assert_raises(OTLP::DecodeError) { OTLP.decode("not gzip", content_encoding: "gzip") }
  end

  def test_a_body_that_inflates_past_the_limit_is_refused
    bomb = Zlib.gzip("\0" * 200_000)

    assert_operator bomb.bytesize, :<, 1_000
    error = assert_raises(OTLP::DecodeError) { OTLP.decode(bomb, content_encoding: "gzip", max_bytes: 10_000) }
    assert_match(/larger than 10000 bytes/, error.message)
  end

  def test_unsupported_content_type_and_encoding
    assert_raises(OTLP::DecodeError) { OTLP.decode("x", content_type: "text/plain") }
    assert_raises(OTLP::DecodeError) { OTLP.decode("x", content_encoding: "br") }
  end

  def test_deeply_nested_attribute_values_are_refused
    value = { "stringValue" => "x" }
    40.times { value = { "arrayValue" => { "values" => [ value ] } } }
    request = json_request(json_span("aaaaaaaaaaaaaaa1", attributes: chat_attributes + [ { "key" => "deep", "value" => value } ]))

    assert_raises(OTLP::DecodeError) { OTLP.decode_request(request) }
    assert_raises(OTLP::DecodeError) { OTLP.decode(JSON.generate(request, max_nesting: false), content_type: "application/json") }
  end

  def test_recognising_an_otlp_request
    assert OTLP.request?(content_type: "application/x-protobuf")
    assert OTLP.request?(content_type: "application/json", body: { "resourceSpans" => [] })
    refute OTLP.request?(content_type: "application/json", body: { "traces" => [] })
    refute OTLP.request?(content_type: "application/json")
  end
end

class TestOTLPDelivery < Minitest::Test
  include TelemetryTestHelpers

  # Captures the request Net::HTTP would have sent.
  def deliver_with(configuration)
    sent = nil
    http = Object.new
    http.define_singleton_method(:use_ssl=) { |_| }
    http.define_singleton_method(:open_timeout=) { |_| }
    http.define_singleton_method(:read_timeout=) { |_| }
    http.define_singleton_method(:request) { |request| sent = request; Net::HTTPOK.new("1.1", "200", "OK") }

    original = Net::HTTP.method(:new)
    Net::HTTP.define_singleton_method(:new) { |*_| http }
    begin
      assert ActiveAgents::Telemetry::Reporter.new(configuration).report(build_trace, sync: true)
    ensure
      Net::HTTP.define_singleton_method(:new, original)
    end
    sent
  end

  def test_otlp_protocol_sends_an_otlp_body_with_custom_headers
    config = fresh_configuration(protocol: :otlp, endpoint: "http://localhost:4318/v1/traces", api_key: nil,
                                 headers: { "x-honeycomb-team" => "abc" })
    request = deliver_with(config)
    body = JSON.parse(request.body)

    assert_equal "/v1/traces", request.path
    assert_equal "application/json", request["Content-Type"]
    assert_equal "abc", request["x-honeycomb-team"]
    assert_nil request["Authorization"]
    assert_equal [ "resourceSpans" ], body.keys
    assert_equal "Agent.action", body["resourceSpans"][0]["scopeSpans"][0]["spans"][0]["name"]
  end

  def test_native_protocol_is_unchanged
    request = deliver_with(fresh_configuration)

    assert_equal "Bearer test-key", request["Authorization"]
    assert_equal %w[traces sdk], JSON.parse(request.body).keys
  end

  def test_otlp_needs_no_api_key_except_for_the_hosted_platform
    assert fresh_configuration(protocol: "otlp", endpoint: "http://collector:4318/v1/traces", api_key: nil).configured?
    refute fresh_configuration(protocol: :otlp, api_key: nil).configured?
    assert fresh_configuration(protocol: :otlp).configured?
    refute fresh_configuration(api_key: nil, endpoint: "http://collector:4318/v1/traces").configured?
  end

  def test_headers_are_redacted_in_to_h
    config = fresh_configuration(protocol: :otlp, headers: { "x-key" => "secret" })

    assert_equal({ "x-key" => "[REDACTED]" }, config.to_h[:headers])
    assert_equal "otlp", config.to_h[:protocol]
  end
end
