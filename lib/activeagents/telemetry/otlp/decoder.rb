# frozen_string_literal: true

require "json"
require "time"

module ActiveAgents
  module Telemetry
    module OTLP
      # Turns an OTLP trace export (as the Hash OTLP/JSON describes) into
      # traces in this gem's wire format, so anything that speaks OpenTelemetry
      # can report to an ActiveAgent dashboard.
      #
      # Spans are read by the OpenTelemetry GenAI semantic conventions
      # (gen_ai.* attributes), with the names older instrumentations and
      # OpenInference use accepted as fallbacks. Each span keeps every
      # attribute it arrived with; the keys the dashboard reads (llm.model,
      # tool.name, ...) are added beside them.
      #
      # An application usually exports all of its spans, not only the model
      # calls. By default only GenAI spans are kept, and a trace holding none
      # is dropped; pass gen_ai_only: false to keep everything.
      class Decoder
        INFERENCE_OPERATIONS = %w[chat generate_content text_completion realtime_inference fetch_response].freeze
        AGENT_OPERATIONS = %w[invoke_agent create_agent invoke_workflow plan].freeze

        # OpenInference's openinference.span.kind values.
        OPENINFERENCE_KINDS = {
          "LLM" => "llm", "EMBEDDING" => "embedding", "TOOL" => "tool",
          "AGENT" => "root", "CHAIN" => "root", "RETRIEVER" => "tool"
        }.freeze

        STATUS_CODES = {
          0 => Span::UNSET, 1 => Span::OK, 2 => Span::ERROR,
          "STATUS_CODE_UNSET" => Span::UNSET, "STATUS_CODE_OK" => Span::OK, "STATUS_CODE_ERROR" => Span::ERROR
        }.freeze

        ERROR_MESSAGE_LIMIT = 500

        Result = Struct.new(:traces, :sdk, :span_count, :dropped_span_count, keyword_init: true)

        def initialize(gen_ai_only: true)
          @gen_ai_only = gen_ai_only
        end

        # @param request [Hash] an ExportTraceServiceRequest
        # @return [Result] traces in the native wire format, each already
        #   assembled (see Assembler), plus the SDK that produced them
        def call(request)
          raise DecodeError, "expected an object with resourceSpans" unless request.is_a?(Hash)

          grouped = {}
          sdk = nil
          seen = 0
          kept = 0

          list(fetch(request, "resourceSpans")).each do |resource_spans|
            next unless resource_spans.is_a?(Hash)

            resource = attributes(fetch(resource_spans, "resource").then { |r| r.is_a?(Hash) ? fetch(r, "attributes") : nil })
            sdk ||= sdk_info(resource)

            list(fetch(resource_spans, "scopeSpans")).each do |scope_spans|
              next unless scope_spans.is_a?(Hash)

              scope = fetch(scope_spans, "scope")
              scope_name = scope.is_a?(Hash) ? scope["name"].to_s : ""

              list(fetch(scope_spans, "spans")).each do |raw|
                next unless raw.is_a?(Hash)

                seen += 1
                span = translate(raw, scope_name)
                next if span.nil?

                kept += 1
                trace = (grouped[span["trace_id"]] ||= new_trace(span["trace_id"], resource))
                trace["spans"] << span
              end
            end
          end

          traces = grouped.values.map { |trace| Assembler.assemble(trace) }
          Result.new(traces: traces, sdk: sdk || default_sdk, span_count: seen, dropped_span_count: seen - kept)
        end

        private

        def new_trace(trace_id, resource)
          {
            "trace_id" => trace_id,
            "service_name" => resource["service.name"]&.to_s,
            "environment" => (resource["deployment.environment.name"] || resource["deployment.environment"])&.to_s,
            "resource_attributes" => resource,
            "format" => FORMAT,
            "spans" => []
          }
        end

        def sdk_info(resource)
          return nil if resource["telemetry.sdk.name"].nil? && resource["telemetry.sdk.language"].nil?

          {
            "name" => (resource["telemetry.sdk.name"] || "opentelemetry").to_s,
            "version" => resource["telemetry.sdk.version"]&.to_s,
            "language" => resource["telemetry.sdk.language"]&.to_s,
            "protocol" => FORMAT
          }.compact
        end

        def default_sdk
          { "name" => "opentelemetry", "protocol" => FORMAT }
        end

        # @return [Hash, nil] the span in the native wire format, or nil when
        #   it is malformed or filtered out
        def translate(raw, scope_name)
          trace_id = id(fetch(raw, "traceId"), 32)
          span_id = id(fetch(raw, "spanId"), 16)
          return nil if trace_id.nil? || span_id.nil?

          attrs = attributes(fetch(raw, "attributes"))
          type = attrs["activeagents.span.type"]&.to_s || type_of(attrs)
          return nil if type.nil? && @gen_ai_only

          started = time(fetch(raw, "startTimeUnixNano"))
          ended = time(fetch(raw, "endTimeUnixNano"))
          events = list(fetch(raw, "events")).grep(Hash).map { |event| translate_event(event) }
          status, message = status_of(fetch(raw, "status"))
          parent = id(fetch(raw, "parentSpanId"), 16)

          name = (attrs.delete("activeagents.span.name") || raw["name"]).to_s
          attrs.delete("activeagents.span.type")
          attrs["otel.scope.name"] = scope_name unless scope_name.empty?
          apply_aliases(type, attrs, raw["name"].to_s)
          apply_error(attrs, message, events) if status == Span::ERROR

          {
            "span_id" => span_id,
            "trace_id" => trace_id,
            "parent_span_id" => parent,
            "source_parent_span_id" => parent,
            "name" => name,
            "type" => type || "span",
            "start_time" => started && iso8601(started),
            "end_time" => ended && iso8601(ended),
            "duration_ms" => started && ended ? ((ended - started) * 1000).round(2) : nil,
            "status" => status,
            "status_message" => message,
            "attributes" => attrs,
            "tokens" => %w[llm embedding].include?(type) ? tokens(attrs) : Span::ZERO_TOKENS.dup,
            "events" => events
          }
        end

        def translate_event(event)
          at = time(fetch(event, "timeUnixNano"))
          { "name" => event["name"].to_s, "timestamp" => at && iso8601(at), "attributes" => attributes(fetch(event, "attributes")) }
        end

        # Which native span type an OTel span is, or nil when it is not a
        # GenAI span at all.
        def type_of(attrs)
          operation = attrs["gen_ai.operation.name"].to_s
          return "llm" if INFERENCE_OPERATIONS.include?(operation)
          return "embedding" if operation == "embeddings"
          return "tool" if operation == "execute_tool"
          return "root" if AGENT_OPERATIONS.include?(operation)

          if (kind = OPENINFERENCE_KINDS[attrs["openinference.span.kind"].to_s.upcase])
            return kind
          end

          return "tool" if attrs.key?("gen_ai.tool.name")
          return "root" if attrs.key?("gen_ai.agent.name") || attrs.key?("gen_ai.agent.id")
          # An unrecognised operation, or an instrumentation older than
          # gen_ai.operation.name: a model was named, so it is a model call.
          return "llm" if attrs.key?("gen_ai.request.model") || attrs.key?("gen_ai.response.model")
          return "root" unless operation.empty?

          nil
        end

        # Adds the attribute names the dashboard reads beside the OTel ones.
        # Never overwrites a key the span already carried.
        def apply_aliases(type, attrs, span_name)
          case type
          when "llm", "embedding"
            put(attrs, "llm.provider", attrs["gen_ai.provider.name"] || attrs["gen_ai.system"])
            put(attrs, "llm.model", attrs["gen_ai.response.model"] || attrs["gen_ai.request.model"] || attrs["llm.model_name"])
            put(attrs, "llm.finish_reason", list(attrs["gen_ai.response.finish_reasons"]).first)
            put(attrs, "llm.instructions", text_of(attrs["gen_ai.system_instructions"]))
            put(attrs, "prompt.input.messages", input_messages(attrs["gen_ai.input.messages"]))
            put(attrs, "llm.prompt", string(attrs["gen_ai.prompt"] || attrs["input.value"])) unless attrs.key?("prompt.input.messages")
            put(attrs, "llm.output.message", output_text(attrs["gen_ai.output.messages"]) || string(attrs["gen_ai.completion"] || attrs["output.value"]))
          when "tool"
            put(attrs, "tool.name", attrs["gen_ai.tool.name"] || span_name.delete_prefix("execute_tool ").then { |n| n.empty? ? nil : n })
            put(attrs, "tool.id", attrs["gen_ai.tool.call.id"])
            put(attrs, "tool.call_id", attrs["gen_ai.tool.call.id"])
            put(attrs, "tool.arguments", string(attrs["gen_ai.tool.call.arguments"] || attrs["input.value"]))
            put(attrs, "tool.result", string(attrs["gen_ai.tool.call.result"] || attrs["output.value"]))
          end

          put(attrs, "agent.class", attrs["gen_ai.agent.name"])
        end

        def apply_error(attrs, message, events)
          exception = events.find { |event| event["name"] == "exception" }&.fetch("attributes", nil) || {}
          put(attrs, "error.type", exception["exception.type"])
          text = message.to_s.empty? ? exception["exception.message"].to_s : message.to_s
          text = attrs["error.type"].to_s if text.empty?
          put(attrs, "error.message", truncate(text)) unless text.empty?
        end

        # gen_ai.usage.output_tokens includes reasoning tokens; the native
        # format counts thinking separately, so it is taken back out.
        def tokens(attrs)
          input = integer(attrs["gen_ai.usage.input_tokens"] || attrs["gen_ai.usage.prompt_tokens"] || attrs["llm.token_count.prompt"])
          output = integer(attrs["gen_ai.usage.output_tokens"] || attrs["gen_ai.usage.completion_tokens"] || attrs["llm.token_count.completion"])
          thinking = [ integer(attrs["gen_ai.usage.reasoning.output_tokens"]), output ].min
          output -= thinking
          { "input" => input, "output" => output, "thinking" => thinking, "total" => input + output + thinking }
        end

        # gen_ai.input.messages as the JSON array of {role, content} the
        # dashboard's conversation view reads.
        def input_messages(value)
          messages = list(structured(value)).grep(Hash).filter_map do |message|
            content = text_of(message["parts"] || message["content"])
            { "role" => (message["role"] || "user").to_s, "content" => content } if content
          end
          messages.empty? ? nil : JSON.generate(messages)
        end

        def output_text(value)
          texts = list(structured(value)).grep(Hash).filter_map { |message| text_of(message["parts"] || message["content"]) }
          texts.empty? ? nil : texts.join("\n")
        end

        # The text of a message's parts ([{type: "text", content: "..."}]),
        # or of a plain string.
        def text_of(value)
          value = structured(value)
          return (value.empty? ? nil : value) if value.is_a?(String)

          texts = list(value).filter_map do |part|
            next part if part.is_a?(String)
            next unless part.is_a?(Hash) && part.fetch("type", "text").to_s == "text"

            (part["content"] || part["text"])&.to_s
          end
          texts.reject(&:empty?).then { |found| found.empty? ? nil : found.join("\n") }
        end

        # Content attributes arrive either structured or as a JSON string,
        # depending on the instrumentation.
        def structured(value)
          return value unless value.is_a?(String)

          stripped = value.lstrip
          return value unless stripped.start_with?("[", "{")

          JSON.parse(value)
        rescue JSON::ParserError
          value
        end

        def string(value)
          case value
          when nil then nil
          when String then value
          else JSON.generate(value)
          end
        end

        def put(attrs, key, value)
          attrs[key] = value unless value.nil? || attrs.key?(key)
        end

        # A list of OTLP KeyValue ([{key, value: {stringValue: ...}}]) as a
        # plain Hash.
        def attributes(pairs)
          list(pairs).each_with_object({}) do |pair, out|
            next unless pair.is_a?(Hash) && pair["key"].is_a?(String)

            out[pair["key"]] = any_value(pair["value"], 0)
          end
        end

        def any_value(value, depth)
          return nil unless value.is_a?(Hash)
          raise DecodeError, "attribute value nested too deeply" if depth > Protobuf::MAX_VALUE_DEPTH

          if value.key?("stringValue") then value["stringValue"].to_s
          elsif value.key?("boolValue") then value["boolValue"] == true
          elsif value.key?("intValue") then integer(value["intValue"])
          elsif value.key?("doubleValue") then value["doubleValue"].to_f
          elsif (array = fetch(value, "arrayValue"))
            list(array.is_a?(Hash) ? array["values"] : nil).map { |item| any_value(item, depth + 1) }
          elsif (map = fetch(value, "kvlistValue"))
            list(map.is_a?(Hash) ? map["values"] : nil).each_with_object({}) do |pair, out|
              out[pair["key"].to_s] = any_value(pair["value"], depth + 1) if pair.is_a?(Hash)
            end
          elsif value.key?("bytesValue") then value["bytesValue"].to_s
          end
        end

        def status_of(status)
          return [ Span::OK, nil ] unless status.is_a?(Hash)

          code = STATUS_CODES.fetch(status["code"], Span::UNSET)
          # OpenTelemetry leaves a successful span's status unset; natively
          # a finished span is OK.
          code = Span::OK if code == Span::UNSET
          [ code, status["message"].to_s.empty? ? nil : truncate(status["message"].to_s) ]
        end

        # Ids are hex in OTLP/JSON. An all-zero or missing parent means none.
        def id(value, length)
          value = value.to_s.downcase
          return nil unless value.match?(/\A\h{#{length}}\z/)
          return nil if value.delete("0").empty?

          value
        end

        def time(nanos)
          nanos = integer(nanos)
          nanos.positive? ? Time.at(nanos / 1_000_000_000, nanos % 1_000_000_000, :nsec).utc : nil
        end

        def iso8601(time)
          time.strftime("%Y-%m-%dT%H:%M:%S.%6N%:z")
        end

        def integer(value)
          case value
          when Integer then value
          when Float then value.finite? ? value.to_i : 0
          when String then value.match?(/\A-?\d+\z/) ? value.to_i : 0
          else 0
          end
        end

        def truncate(string)
          string.length > ERROR_MESSAGE_LIMIT ? "#{string[0, ERROR_MESSAGE_LIMIT - 1]}…" : string
        end

        def list(value)
          value.is_a?(Array) ? value : []
        end

        # OTLP/JSON names fields in lowerCamelCase; receivers may also take
        # the proto's snake_case names.
        def fetch(hash, key)
          return hash[key] if hash.key?(key)

          hash[key.gsub(/[A-Z]/) { |letter| "_#{letter.downcase}" }]
        end
      end
    end
  end
end
