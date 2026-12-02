# frozen_string_literal: true

require "json"
require "stringio"
require "zlib"

module ActiveAgents
  module Telemetry
    # OpenTelemetry's wire protocol (OTLP) for traces, in both directions:
    #
    #   OTLP.decode(body, content_type: "application/x-protobuf")
    #   # => traces in the native wire format, for an ingest endpoint
    #
    #   OTLP.encode(traces)
    #   # => an OTLP/JSON request body, for any OpenTelemetry collector
    #
    # Only OTLP over HTTP is covered (protobuf and JSON bodies, optionally
    # gzipped); OTLP over gRPC is not.
    module OTLP
      # Raised when a request body is not a readable OTLP trace export.
      class DecodeError < StandardError; end

      # Marks a trace or SDK block that came through OTLP.
      FORMAT = "otlp"

      PROTOBUF = "application/x-protobuf"
      JSON_TYPE = "application/json"

      # Largest body accepted after decompression.
      MAX_BYTES = 32 * 1024 * 1024

      class << self
        # @param body [String] the request body
        # @param content_type [String] application/x-protobuf or
        #   application/json (parameters such as charset are ignored)
        # @param content_encoding [String, nil] "gzip" when the body is
        #   compressed
        # @param gen_ai_only [Boolean] keep only GenAI spans (see Decoder)
        # @return [Decoder::Result]
        # @raise [DecodeError]
        def decode(body, content_type: PROTOBUF, content_encoding: nil, gen_ai_only: true, max_bytes: MAX_BYTES)
          body = inflate(body.to_s, content_encoding, max_bytes)
          raise DecodeError, "body larger than #{max_bytes} bytes" if body.bytesize > max_bytes

          decode_request(parse(body, content_type), gen_ai_only: gen_ai_only)
        end

        # @param request [Hash] an already-parsed OTLP/JSON request
        # @return [Decoder::Result]
        def decode_request(request, gen_ai_only: true)
          Decoder.new(gen_ai_only: gen_ai_only).call(request)
        rescue DecodeError
          raise
        rescue StandardError => e
          raise DecodeError, "unreadable OTLP request: #{e.class}: #{e.message}"
        end

        # @param traces [Array<Hash, Trace>]
        # @return [Hash] an OTLP/JSON ExportTraceServiceRequest
        def encode(traces, sdk: {})
          traces = [ traces ] unless traces.is_a?(Array)
          Encoder.new.call(traces.map { |trace| trace.is_a?(Trace) ? trace.to_h : trace }, sdk: sdk)
        end

        # Whether a request is an OTLP trace export rather than the native
        # {"traces": [...]} envelope.
        def request?(content_type:, body: nil)
          return true if media_type(content_type) == PROTOBUF

          body.is_a?(Hash) && (body.key?("resourceSpans") || body.key?("resource_spans"))
        end

        def media_type(content_type)
          content_type.to_s.split(";").first.to_s.strip.downcase
        end

        private

        def parse(body, content_type)
          case media_type(content_type)
          when PROTOBUF
            Protobuf.decode_request(body)
          when JSON_TYPE, ""
            JSON.parse(body)
          else
            raise DecodeError, "unsupported content type #{media_type(content_type).inspect}"
          end
        rescue JSON::ParserError => e
          raise DecodeError, "invalid JSON: #{e.message}"
        end

        # Reads at most max_bytes + 1 of the decompressed body, so a small
        # request cannot expand without bound.
        def inflate(body, content_encoding, max_bytes)
          case content_encoding.to_s.strip.downcase
          when "", "identity"
            body
          when "gzip"
            Zlib::GzipReader.new(StringIO.new(body)).read(max_bytes + 1).to_s
          else
            raise DecodeError, "unsupported content encoding #{content_encoding.inspect}"
          end
        rescue Zlib::Error => e
          raise DecodeError, "invalid gzip body: #{e.message}"
        end
      end
    end
  end
end

require_relative "otlp/protobuf"
require_relative "otlp/assembler"
require_relative "otlp/decoder"
require_relative "otlp/encoder"
