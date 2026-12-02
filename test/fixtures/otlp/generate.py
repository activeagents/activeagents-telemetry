"""Regenerates the OTLP fixtures with the reference OpenTelemetry Python SDK.

    pip install opentelemetry-sdk opentelemetry-exporter-otlp-proto-http
    python test/fixtures/otlp/generate.py

Each fixture is the exact request body the SDK's OTLP/HTTP exporter sent, so
the Ruby decoder is tested against bytes it did not write itself.
"""
import http.server, json, os, threading

from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.http import Compression
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import SimpleSpanProcessor, BatchSpanProcessor
from opentelemetry.sdk.trace.id_generator import IdGenerator
from opentelemetry.trace import SpanKind, Status, StatusCode

HERE = os.path.dirname(os.path.abspath(__file__))
captured = []


class Capture(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        captured.append((dict(self.headers), body))
        self.send_response(200)
        self.send_header("Content-Type", "application/x-protobuf")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


class Sequential(IdGenerator):
    """Fixed ids, so regenerating the fixtures leaves the tests valid."""

    def __init__(self):
        self.spans = 0

    def generate_trace_id(self):
        return 0x5B8EFFF798038103D269B633813FC60C

    def generate_span_id(self):
        self.spans += 1
        return 0xEEE19B7EC3C1B100 + self.spans


def provider(endpoint, processor, compression):
    resource = Resource.create({
        "service.name": "support-api",
        "deployment.environment.name": "staging",
        "service.version": "2.4.1",
    })
    tp = TracerProvider(resource=resource, id_generator=Sequential())
    tp.add_span_processor(processor(OTLPSpanExporter(endpoint=endpoint, compression=compression,
                                                     headers={"Authorization": "Bearer test-key"})))
    return tp


def emit(tp):
    tracer = tp.get_tracer("opentelemetry.instrumentation.openai_v2", "2.1b0")
    app = tp.get_tracer("opentelemetry.instrumentation.flask", "0.50b0")
    with app.start_as_current_span("POST /support", kind=SpanKind.SERVER,
                                   attributes={"http.request.method": "POST", "http.route": "/support"}):
        with app.start_as_current_span("SELECT tickets", kind=SpanKind.CLIENT, attributes={"db.system.name": "postgresql"}):
            pass
        with tracer.start_as_current_span("invoke_agent SupportAgent", attributes={
            "gen_ai.operation.name": "invoke_agent",
            "gen_ai.agent.name": "SupportAgent",
            "gen_ai.agent.id": "agent_7",
            "gen_ai.provider.name": "openai",
            "gen_ai.usage.input_tokens": 190,
            "gen_ai.usage.output_tokens": 61,
        }):
            with tracer.start_as_current_span("chat gpt-4o", kind=SpanKind.CLIENT, attributes={
                "gen_ai.operation.name": "chat",
                "gen_ai.provider.name": "openai",
                "gen_ai.request.model": "gpt-4o",
                "gen_ai.response.model": "gpt-4o-2024-08-06",
                "gen_ai.request.temperature": 0.2,
                "gen_ai.request.stream": False,
                "gen_ai.response.finish_reasons": ["tool_calls"],
                "gen_ai.usage.input_tokens": 120,
                "gen_ai.usage.output_tokens": 40,
                "gen_ai.usage.reasoning.output_tokens": 15,
                "gen_ai.system_instructions": json.dumps([{"type": "text", "content": "You help customers."}]),
                "gen_ai.input.messages": json.dumps([
                    {"role": "user", "parts": [{"type": "text", "content": "Where is order 81?"}]},
                ]),
                "gen_ai.output.messages": json.dumps([
                    {"role": "assistant", "finish_reason": "tool_call", "parts": [
                        {"type": "tool_call", "id": "call_1", "name": "lookup_order", "arguments": {"id": 81}}]},
                ]),
            }):
                pass
            with tracer.start_as_current_span("execute_tool lookup_order", attributes={
                "gen_ai.operation.name": "execute_tool",
                "gen_ai.tool.name": "lookup_order",
                "gen_ai.tool.call.id": "call_1",
                "gen_ai.tool.type": "function",
                "gen_ai.tool.call.arguments": json.dumps({"id": 81}),
                "gen_ai.tool.call.result": json.dumps({"status": "shipped"}),
            }):
                pass
            with tracer.start_as_current_span("execute_tool refund", attributes={
                "gen_ai.operation.name": "execute_tool",
                "gen_ai.tool.name": "refund",
                "gen_ai.tool.call.id": "call_2",
            }) as span:
                try:
                    raise PermissionError("refunds need approval")
                except PermissionError as error:
                    span.record_exception(error)
                    span.set_attribute("error.type", "PermissionError")
                    span.set_status(Status(StatusCode.ERROR, "refunds need approval"))
            with tracer.start_as_current_span("chat gpt-4o", kind=SpanKind.CLIENT, attributes={
                "gen_ai.operation.name": "chat",
                "gen_ai.provider.name": "openai",
                "gen_ai.request.model": "gpt-4o",
                "gen_ai.response.finish_reasons": ["stop"],
                "gen_ai.usage.input_tokens": 70,
                "gen_ai.usage.output_tokens": 21,
                "gen_ai.output.messages": json.dumps([
                    {"role": "assistant", "finish_reason": "stop",
                     "parts": [{"type": "text", "content": "Order 81 has shipped."}]},
                ]),
            }):
                pass


def write(name, body):
    with open(os.path.join(HERE, name), "wb") as handle:
        handle.write(body)


server = http.server.HTTPServer(("127.0.0.1", 0), Capture)
threading.Thread(target=server.serve_forever, daemon=True).start()
endpoint = f"http://127.0.0.1:{server.server_port}/v1/traces"

# One request per span, in the order spans end: children before parents.
tp = provider(endpoint, SimpleSpanProcessor, Compression.NoCompression)
emit(tp)
tp.shutdown()
for index, (_, body) in enumerate(captured):
    write(f"streamed_{index}.bin", body)
streamed = len(captured)

# The whole trace in one gzipped request, as a batching exporter sends it.
tp = provider(endpoint, BatchSpanProcessor, Compression.Gzip)
emit(tp)
tp.shutdown()
headers, body = captured[streamed]
assert headers.get("Content-Encoding") == "gzip", headers
write("batch.bin.gz", body)

server.shutdown()
print(f"wrote {streamed} streamed requests and 1 gzipped batch")
