# frozen_string_literal: true

require "json"
require "time"

module ActiveAgents
  module Telemetry
    module OTLP
      # Writes traces in this gem's wire format as an OTLP/JSON
      # ExportTraceServiceRequest, so they can be sent to any OpenTelemetry
      # collector or vendor (see Configuration#protocol).
      #
      # Spans are named and attributed by the OpenTelemetry GenAI semantic
      # conventions. The native attributes are kept beside the gen_ai.* ones,
      # and the native span name and type travel as activeagents.span.*, so
      # a dashboard that receives the export reads it back unchanged.
      class Encoder
        KIND_INTERNAL = 1
        KIND_CLIENT = 3

        STATUS_CODES = { Span::UNSET => 0, Span::OK => 1, Span::ERROR => 2 }.freeze
        OPERATIONS = { "llm" => "chat", "embedding" => "embeddings", "tool" => "execute_tool" }.freeze
        SCOPE = "activeagents-telemetry"

        # @param traces [Array<Hash>] serialized traces (Trace#to_h)
        # @param sdk [Hash] the reporter's sdk block ("name", "version")
        # @return [Hash] { "resourceSpans" => [...] }
        def call(traces, sdk: {})
          {
            "resourceSpans" => traces.map do |trace|
              {
                "resource" => { "attributes" => key_values(resource(trace, sdk)) },
                "scopeSpans" => [ {
                  "scope" => { "name" => (sdk["name"] || SCOPE).to_s, "version" => sdk["version"].to_s },
                  "spans" => Array(trace["spans"]).map { |span| encode_span(span, trace) }
                } ]
              }
            end
          }
        end

        private

        def resource(trace, sdk)
          (trace["resource_attributes"] || {}).merge(
            "service.name" => trace["service_name"],
            "deployment.environment.name" => trace["environment"],
            "telemetry.sdk.name" => (sdk["name"] || SCOPE).to_s,
            "telemetry.sdk.version" => sdk["version"],
            "telemetry.sdk.language" => "ruby"
          ).compact
        end

        def encode_span(span, trace)
          type = span["type"].to_s
          attributes = gen_ai_attributes(type, span).merge(span["attributes"] || {})
          attributes["activeagents.span.name"] = span["name"]
          attributes["activeagents.span.type"] = type

          {
            "traceId" => span["trace_id"] || trace["trace_id"],
            "spanId" => span["span_id"],
            "parentSpanId" => span["parent_span_id"],
            "name" => span_name(type, span, attributes),
            "kind" => %w[llm embedding].include?(type) ? KIND_CLIENT : KIND_INTERNAL,
            "startTimeUnixNano" => nanos(span["start_time"]),
            "endTimeUnixNano" => nanos(span["end_time"] || span["start_time"]),
            "attributes" => key_values(attributes),
            "events" => Array(span["events"]).map { |event| encode_event(event) },
            "status" => { "code" => STATUS_CODES.fetch(span["status"], 0), "message" => span["status_message"] }.compact
          }.compact
        end

        def encode_event(event)
          { "name" => event["name"].to_s, "timeUnixNano" => nanos(event["timestamp"]), "attributes" => key_values(event["attributes"] || {}) }
        end

        # The convention's attributes for a native span. Values the span
        # already carries under a gen_ai.* key win in #encode_span.
        def gen_ai_attributes(type, span)
          native = span["attributes"] || {}
          tokens = span["tokens"] || {}
          out = {}

          case type
          when "llm", "embedding"
            out["gen_ai.operation.name"] = OPERATIONS[type]
            out["gen_ai.provider.name"] = native["llm.provider"] || native["agent.provider"]
            out["gen_ai.request.model"] = native["llm.model"] || native["agent.model"]
            out["gen_ai.response.finish_reasons"] = [ native["llm.finish_reason"] ] if native["llm.finish_reason"]
            if tokens.values_at("input", "output", "thinking").any? { |count| count.to_i.positive? }
              out["gen_ai.usage.input_tokens"] = tokens["input"].to_i
              # The convention's output count includes reasoning tokens.
              out["gen_ai.usage.output_tokens"] = tokens["output"].to_i + tokens["thinking"].to_i
              out["gen_ai.usage.reasoning.output_tokens"] = tokens["thinking"].to_i if tokens["thinking"].to_i.positive?
            end
          when "tool"
            out["gen_ai.operation.name"] = OPERATIONS[type]
            out["gen_ai.tool.name"] = native["tool.name"] || span["name"].to_s.delete_prefix("tool.")
            out["gen_ai.tool.call.id"] = native["tool.id"] || native["tool.call_id"]
            out["gen_ai.tool.call.arguments"] = native["tool.input.args"] || native["tool.arguments"]
            out["gen_ai.tool.call.result"] = native["tool.output.result"] || native["tool.result"]
          when "root"
            if native["agent.class"]
              out["gen_ai.operation.name"] = "invoke_agent"
              out["gen_ai.agent.name"] = native["agent.class"]
              out["gen_ai.provider.name"] = native["agent.provider"]
              out["gen_ai.request.model"] = native["agent.model"]
            end
          end

          out["error.type"] = native["error.type"] || "_OTHER" if span["status"] == Span::ERROR
          out.compact
        end

        # "{operation} {target}", as the conventions name GenAI spans.
        def span_name(type, span, attributes)
          operation = attributes["gen_ai.operation.name"]
          target = case type
          when "llm", "embedding" then attributes["gen_ai.request.model"]
          when "tool" then attributes["gen_ai.tool.name"]
          when "root" then attributes["gen_ai.agent.name"]
          end
          operation && target ? "#{operation} #{target}" : span["name"].to_s
        end

        def key_values(hash)
          hash.filter_map do |key, value|
            { "key" => key.to_s, "value" => any_value(value) } unless value.nil?
          end
        end

        def any_value(value)
          case value
          when String then { "stringValue" => value }
          when Symbol then { "stringValue" => value.to_s }
          when true, false then { "boolValue" => value }
          # int64 travels as a string in OTLP/JSON.
          when Integer then { "intValue" => value.to_s }
          when Float then { "doubleValue" => value }
          when Array then { "arrayValue" => { "values" => value.map { |item| any_value(item) } } }
          when Hash then { "kvlistValue" => { "values" => key_values(value) } }
          else { "stringValue" => value.to_s }
          end
        end

        def nanos(timestamp)
          return nil if timestamp.nil?

          time = timestamp.is_a?(Time) ? timestamp : Time.iso8601(timestamp.to_s)
          (time.to_i * 1_000_000_000 + time.nsec).to_s
        rescue ArgumentError
          nil
        end
      end
    end
  end
end
