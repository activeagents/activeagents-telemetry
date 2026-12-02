# frozen_string_literal: true

module ActiveAgents
  module Telemetry
    module OTLP
      # Reads an OTLP ExportTraceServiceRequest from its protobuf encoding into
      # the same Hash shape OTLP/JSON uses (lowerCamelCase keys, hex ids), so
      # one translator serves both encodings.
      #
      # Written by hand against opentelemetry/proto/trace/v1/trace.proto rather
      # than generated: the trace messages are small and frozen (the proto is
      # stable), and this keeps google-protobuf, a native extension, out of
      # every app that only wants to send or receive traces. Unknown fields
      # are skipped, as protobuf requires.
      module Protobuf
        VARINT = 0
        FIXED64 = 1
        BYTES = 2
        FIXED32 = 5

        # Nesting allowed inside one attribute value (arrays of maps of ...).
        MAX_VALUE_DEPTH = 32

        module_function

        # @param bytes [String] the request body
        # @return [Hash] { "resourceSpans" => [...] }
        def decode_request(bytes)
          resource_spans = []
          each_field(bytes.b) do |number, type, value|
            resource_spans << resource_spans(value) if number == 1 && type == BYTES
          end
          { "resourceSpans" => resource_spans }
        end

        def resource_spans(bytes)
          out = { "scopeSpans" => [] }
          each_field(bytes) do |number, type, value|
            next unless type == BYTES

            case number
            when 1 then out["resource"] = resource(value)
            when 2 then out["scopeSpans"] << scope_spans(value)
            end
          end
          out
        end

        def resource(bytes)
          attributes = []
          each_field(bytes) do |number, type, value|
            attributes << key_value(value, 0) if number == 1 && type == BYTES
          end
          { "attributes" => attributes }
        end

        def scope_spans(bytes)
          out = { "spans" => [] }
          each_field(bytes) do |number, type, value|
            next unless type == BYTES

            case number
            when 1 then out["scope"] = scope(value)
            when 2 then out["spans"] << span(value)
            end
          end
          out
        end

        def scope(bytes)
          out = {}
          each_field(bytes) do |number, type, value|
            next unless type == BYTES

            case number
            when 1 then out["name"] = text(value)
            when 2 then out["version"] = text(value)
            end
          end
          out
        end

        def span(bytes)
          out = { "attributes" => [], "events" => [] }
          each_field(bytes) do |number, type, value|
            case [ number, type ]
            when [ 1, BYTES ] then out["traceId"] = hex(value)
            when [ 2, BYTES ] then out["spanId"] = hex(value)
            when [ 4, BYTES ] then out["parentSpanId"] = hex(value)
            when [ 5, BYTES ] then out["name"] = text(value)
            when [ 6, VARINT ] then out["kind"] = value
            when [ 7, FIXED64 ] then out["startTimeUnixNano"] = value
            when [ 8, FIXED64 ] then out["endTimeUnixNano"] = value
            when [ 9, BYTES ] then out["attributes"] << key_value(value, 0)
            when [ 11, BYTES ] then out["events"] << event(value)
            when [ 15, BYTES ] then out["status"] = status(value)
            end
          end
          out
        end

        def event(bytes)
          out = { "attributes" => [] }
          each_field(bytes) do |number, type, value|
            case [ number, type ]
            when [ 1, FIXED64 ] then out["timeUnixNano"] = value
            when [ 2, BYTES ] then out["name"] = text(value)
            when [ 3, BYTES ] then out["attributes"] << key_value(value, 0)
            end
          end
          out
        end

        def status(bytes)
          out = {}
          each_field(bytes) do |number, type, value|
            case [ number, type ]
            when [ 2, BYTES ] then out["message"] = text(value)
            when [ 3, VARINT ] then out["code"] = value
            end
          end
          out
        end

        def key_value(bytes, depth)
          out = {}
          each_field(bytes) do |number, type, value|
            next unless type == BYTES

            case number
            when 1 then out["key"] = text(value)
            when 2 then out["value"] = any_value(value, depth)
            end
          end
          out
        end

        def any_value(bytes, depth)
          raise DecodeError, "attribute value nested too deeply" if depth > MAX_VALUE_DEPTH

          out = {}
          each_field(bytes) do |number, type, value|
            case [ number, type ]
            when [ 1, BYTES ] then out = { "stringValue" => text(value) }
            when [ 2, VARINT ] then out = { "boolValue" => value != 0 }
            when [ 3, VARINT ] then out = { "intValue" => signed64(value) }
            when [ 4, FIXED64 ] then out = { "doubleValue" => [ value ].pack("Q<").unpack1("E") }
            when [ 5, BYTES ] then out = { "arrayValue" => { "values" => repeated(value) { |item| any_value(item, depth + 1) } } }
            when [ 6, BYTES ] then out = { "kvlistValue" => { "values" => repeated(value) { |item| key_value(item, depth + 1) } } }
            when [ 7, BYTES ] then out = { "bytesValue" => [ value ].pack("m0") }
            end
          end
          out
        end

        # The elements of a message whose only field is `repeated X = 1`
        # (ArrayValue, KeyValueList).
        def repeated(bytes)
          items = []
          each_field(bytes) do |number, type, value|
            items << yield(value) if number == 1 && type == BYTES
          end
          items
        end

        # Yields (field number, wire type, value) for each field in a message.
        # A length-delimited value is yielded as its raw bytes.
        def each_field(bytes)
          position = 0
          size = bytes.bytesize
          while position < size
            tag, position = varint(bytes, position)
            number = tag >> 3
            type = tag & 0x7
            raise DecodeError, "invalid field number 0" if number.zero?

            case type
            when VARINT
              value, position = varint(bytes, position)
            when FIXED64
              value = slice(bytes, position, 8).unpack1("Q<")
              position += 8
            when BYTES
              length, position = varint(bytes, position)
              value = slice(bytes, position, length)
              position += length
            when FIXED32
              value = slice(bytes, position, 4).unpack1("L<")
              position += 4
            else
              raise DecodeError, "unsupported wire type #{type}"
            end
            yield number, type, value
          end
        end

        def varint(bytes, position)
          result = 0
          shift = 0
          loop do
            byte = bytes.getbyte(position)
            raise DecodeError, "truncated varint" if byte.nil?
            raise DecodeError, "varint too long" if shift > 63

            position += 1
            result |= (byte & 0x7f) << shift
            return [ result & 0xffff_ffff_ffff_ffff, position ] if byte < 0x80

            shift += 7
          end
        end

        def slice(bytes, position, length)
          raise DecodeError, "truncated field" if position + length > bytes.bytesize

          bytes.byteslice(position, length)
        end

        def signed64(value)
          value >= 0x8000_0000_0000_0000 ? value - 0x1_0000_0000_0000_0000 : value
        end

        def hex(bytes)
          bytes.unpack1("H*")
        end

        # Strings on the wire are UTF-8; a reporter that sent something else
        # gets it scrubbed rather than the whole request refused.
        def text(bytes)
          string = bytes.dup.force_encoding(Encoding::UTF_8)
          string.valid_encoding? ? string : string.scrub("�")
        end
      end
    end
  end
end
