# frozen_string_literal: true

require "time"

module ActiveAgents
  module Telemetry
    module OTLP
      # Shapes the spans of one OTLP trace into what the dashboard expects of
      # a trace: exactly one root, every other span reachable from it, and
      # each token counted once.
      #
      # OpenTelemetry exports spans as they end, in batches, so one trace
      # arrives over several requests and a parent usually arrives after its
      # children. And because non-GenAI spans are filtered out, a kept span's
      # parent may never arrive at all. So assembly is repeatable: store the
      # result, and when more spans of the trace arrive call .merge with what
      # is stored and what arrived.
      module Assembler
        SYNTHETIC = "otel.synthetic_root"

        module_function

        # @param trace [Hash] a native trace whose spans carry
        #   source_parent_span_id (the parent as the exporter reported it)
        # @return [Hash] the trace with spans re-rooted and a timestamp
        def assemble(trace)
          spans = normalize(trace["spans"])
          ids = spans.to_h { |span| [ span["span_id"], true ] }

          spans.each do |span|
            parent = span.key?("source_parent_span_id") ? span["source_parent_span_id"] : span["parent_span_id"]
            span["parent_span_id"] = ids[parent] ? parent : nil
          end

          roll_up_tokens(spans)
          tops = spans.select { |span| span["parent_span_id"].nil? }
          if tops.size > 1
            root = synthetic_root(trace, spans, tops)
            tops.each { |span| span["parent_span_id"] = root["span_id"] }
            spans.unshift(root)
          end

          trace.merge(
            "spans" => spans,
            "timestamp" => spans.filter_map { |span| span["end_time"] || span["start_time"] }.max || now
          )
        end

        # The trace with +incoming+ spans added to it. A span that arrives
        # twice (an exporter retrying a batch) replaces its earlier copy.
        #
        # @param trace [Hash] a trace as .assemble returned it
        # @param incoming [Array<Hash>] spans of the same trace
        def merge(trace, incoming)
          assemble(trace.merge("spans" => Array(trace["spans"]) + Array(incoming)))
        end

        # Spans as string-keyed hashes, without an earlier synthetic root,
        # one per span id, oldest first.
        def normalize(spans)
          Array(spans)
            .select { |span| span.is_a?(Hash) }
            .map { |span| span.transform_keys(&:to_s) }
            .reject { |span| span.dig("attributes", SYNTHETIC) }
            .each_with_object({}) { |span, by_id| by_id[span["span_id"]] = span }
            .values
            .sort_by { |span| span["start_time"].to_s }
        end

        # Two instrumentations often cover one model call (a framework's span
        # around the provider SDK's), and each reports the usage. Count the
        # innermost: a model span with a model span beneath it gives up its
        # tokens.
        def roll_up_tokens(spans)
          by_id = spans.to_h { |span| [ span["span_id"], span ] }

          spans.each do |span|
            next unless span["type"] == "llm" && token_sum(span).positive?

            ancestor = by_id[span["parent_span_id"]]
            hops = 0
            while ancestor && hops < 64
              if ancestor["type"] == "llm" && token_sum(ancestor).positive?
                ancestor["attributes"] = (ancestor["attributes"] || {}).merge("otel.usage.counted_on_child" => true)
                ancestor["tokens"] = Span::ZERO_TOKENS.dup
              end
              ancestor = by_id[ancestor["parent_span_id"]]
              hops += 1
            end
          end
        end

        def token_sum(span)
          tokens = span["tokens"] || {}
          tokens["input"].to_i + tokens["output"].to_i + tokens["thinking"].to_i
        end

        # Stands in for the application span the kept spans hung from. Its id
        # is derived from the trace id, so reassembling yields the same span.
        def synthetic_root(trace, spans, tops)
          started = spans.filter_map { |span| span["start_time"] }.min
          ended = spans.filter_map { |span| span["end_time"] }.max
          failed = tops.find { |span| span["status"] == Span::ERROR }
          agent = (tops + spans).filter_map { |span| span.dig("attributes", "agent.class") }.first

          attributes = { SYNTHETIC => true }
          attributes["agent.class"] = agent if agent
          if failed
            attributes["error.message"] = failed.dig("attributes", "error.message")
            attributes["error.type"] = failed.dig("attributes", "error.type")
          end

          {
            "span_id" => trace["trace_id"].to_s[0, 16],
            "trace_id" => trace["trace_id"],
            "parent_span_id" => nil,
            "source_parent_span_id" => nil,
            "name" => agent || trace["service_name"] || "trace",
            "type" => "root",
            "start_time" => started,
            "end_time" => ended,
            "duration_ms" => duration_ms(started, ended),
            "status" => failed ? Span::ERROR : Span::OK,
            "status_message" => failed && failed["status_message"],
            "attributes" => attributes.compact,
            "tokens" => Span::ZERO_TOKENS.dup,
            "events" => []
          }
        end

        def duration_ms(started, ended)
          return nil unless started && ended

          ((Time.iso8601(ended) - Time.iso8601(started)) * 1000).round(2)
        rescue ArgumentError
          nil
        end

        def now
          Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%6N%:z")
        end
      end
    end
  end
end
