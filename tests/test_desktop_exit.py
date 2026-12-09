"""Exercise the Debian preflight without a VM or a public network connection."""
from contextlib import redirect_stdout
import io
from pathlib import Path
import runpy
import unittest
from unittest.mock import Mock, call


probe = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Resources/Debian/check-desktop-exit.py"))
check = probe["check"]
public_ip = probe["public_ip"]
first_host, second_host = probe["SOURCES"]


class DesktopExitTests(unittest.TestCase):
    def test_two_independent_observations_must_match_binding(self):
        query = Mock(side_effect=["1.1.1.1", "1.1.1.1"])
        with redirect_stdout(io.StringIO()) as output:
            check(b"1.1.1.1\n", query)
        self.assertEqual(query.call_args_list, [call(first_host), call(second_host)])
        self.assertEqual(output.getvalue(), "[workbench] GUEST_IP 1.1.1.1\n")

    def test_matching_sources_different_from_binding(self):
        with redirect_stdout(io.StringIO()) as output:
            with self.assertRaisesRegex(ValueError, r"绑定 IP 1\.1\.1\.1，Debian 实测 IP 8\.8\.8\.8"):
                check(b"1.1.1.1", Mock(return_value="8.8.8.8"))
        self.assertEqual(output.getvalue(), "[workbench] GUEST_IP 8.8.8.8\n")

    def test_missing_or_conflicting_evidence_has_no_consensus(self):
        for results in [["1.1.1.1", "8.8.8.8"], ["1.1.1.1", TimeoutError()],
                        [OSError(), "1.1.1.1"], [ValueError(), OSError()]]:
            with self.subTest(results=results), redirect_stdout(io.StringIO()) as output:
                with self.assertRaisesRegex(ValueError, "未能取得一致") as captured:
                    check(b"1.1.1.1", Mock(side_effect=results))
                for hostname in (first_host, second_host):
                    self.assertIn(hostname, str(captured.exception))
                self.assertEqual(output.getvalue(), "")

    def test_empty_or_invalid_binding_never_sends_probe(self):
        query = Mock()
        for data in [b"", b"1.1.1", b"127.0.0.1", b"224.0.0.1", b"::1", b"1.1.1.1\ninjected"]:
            with self.subTest(data=data), self.assertRaisesRegex(ValueError, "绑定 IP 缺失或无效"):
                check(data, query)
        query.assert_not_called()

    def test_untrusted_echo_body_validation(self):
        self.assertEqual(public_ip(b" 1.1.1.1\n"), "1.1.1.1")
        for data in [b"1.1.1.1" + b" " * 64, b"8.8.8.8\n9.9.9.9", b"\xff", b"10.0.0.1"]:
            with self.subTest(data=data), self.assertRaises(ValueError):
                public_ip(data)


if __name__ == "__main__":
    unittest.main()
