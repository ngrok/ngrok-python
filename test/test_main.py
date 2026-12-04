from ngrok import __main__, ngrok_parser
import os
import tempfile
import unittest


class TestNgrokMain(unittest.IsolatedAsyncioTestCase):
    def parser_test(self, args_str, pipe_expect, tcp_expect):
        parser = ngrok_parser.get_parser()
        args, unknown = parser.parse_known_args(args_str.split())
        self.assertEqual(pipe_expect, __main__.get_pipe_string(args))
        self.assertEqual(tcp_expect, __main__.get_tcp_string(args))

    def test_uvicorn(self):
        self.parser_test("uvicorn", None, None)
        self.parser_test("uvicorn --host 0.0.0.0", None, "0.0.0.0:8000")
        self.parser_test("uvicorn --host 127.0.0.1", None, "127.0.0.1:8000")
        self.parser_test("uvicorn --host 192.168.2.1", None, "192.168.2.1:8000")
        self.parser_test("uvicorn --host localhost", None, "localhost:8000")
        self.parser_test("uvicorn --port 1234", None, "localhost:1234")
        self.parser_test("uvicorn --host localhost --port 1234", None, "localhost:1234")
        # ipv6
        self.parser_test("uvicorn --host ::", None, ":::8000")
        self.parser_test("uvicorn --host :: --port 1234", None, ":::1234")
        # pipe
        self.parser_test("uvicorn --uds /uvicorn.sock", "/uvicorn.sock", None)
        self.parser_test("uvicorn --fd 42", None, None)

    def test_gunicorn(self):
        self.parser_test("gunicorn", None, None)
        self.parser_test("gunicorn --bind 0.0.0.0", None, "0.0.0.0:8000")
        self.parser_test("gunicorn --bind 127.0.0.1", None, "127.0.0.1:8000")
        self.parser_test("gunicorn --bind 192.168.2.1", None, "192.168.2.1:8000")
        self.parser_test("gunicorn --bind localhost", None, "localhost:8000")
        self.parser_test("gunicorn --bind :1234", None, "localhost:1234")
        self.parser_test("gunicorn --bind localhost:1234", None, "localhost:1234")
        os.environ["PORT"] = "1234"
        self.parser_test("gunicorn --bind localhost", None, "localhost:1234")
        del os.environ["PORT"]
        # ipv6
        self.parser_test("gunicorn --bind [::]", None, "[::]:8000")
        self.parser_test("gunicorn --bind [::]:1234", None, "[::]:1234")
        # pipe
        self.parser_test("gunicorn --bind unix:/uvicorn.sock", "/uvicorn.sock", None)
        self.parser_test("gunicorn --bind fd://42", None, None)

    def test_pooling_enabled_flag(self):
        parser = ngrok_parser.get_parser()
        args, unknown = parser.parse_known_args("uvicorn".split())
        self.assertFalse(args.pooling_enabled)
        args, unknown = parser.parse_known_args("uvicorn --pooling-enabled".split())
        self.assertTrue(args.pooling_enabled)

    def test_traffic_policy_flag(self):
        parser = ngrok_parser.get_parser()
        args, unknown = parser.parse_known_args("uvicorn".split())
        self.assertIsNone(args.traffic_policy)
        args, unknown = parser.parse_known_args(
            "uvicorn --traffic-policy policy.yml".split()
        )
        self.assertEqual("policy.yml", args.traffic_policy)


class FakeHttpEndpointBuilder:
    """Records calls instead of talking to a real ngrok session, so
    configure_listener's flag-wiring can be tested without a live connection."""

    def __init__(self):
        self.calls = []

    def __getattr__(self, name):
        def record(*args):
            self.calls.append((name,) + args)
            return self

        return record


class FakeSession:
    def __init__(self):
        self.builder = FakeHttpEndpointBuilder()

    def http_endpoint(self):
        return self.builder


class TestConfigureListener(unittest.TestCase):
    def configure(self, argv):
        parser = ngrok_parser.get_parser()
        args, unknown = parser.parse_known_args(argv)
        session = FakeSession()
        __main__.configure_listener(session, args)
        return session.builder.calls

    def test_pooling_enabled_calls_builder(self):
        self.assertIn(
            ("pooling_enabled", True), self.configure(["uvicorn", "--pooling-enabled"])
        )
        self.assertNotIn(
            "pooling_enabled", [call[0] for call in self.configure(["uvicorn"])]
        )

    def test_traffic_policy_reads_file_and_calls_builder(self):
        policy_doc = "on_http_request:\n  - actions:\n      - type: deny\n"
        with tempfile.TemporaryDirectory() as tmpdir:
            # A list, not a split string: a temp dir path can contain
            # whitespace (e.g. a macOS CI runner's home directory), which
            # would otherwise split into multiple, wrong argv tokens.
            policy_path = os.path.join(tmpdir, "test_policy.yml")
            with open(policy_path, "w", encoding="utf-8") as f:
                f.write(policy_doc)
            calls = self.configure(["uvicorn", "--traffic-policy", policy_path])
            self.assertIn(("traffic_policy", policy_doc), calls)
