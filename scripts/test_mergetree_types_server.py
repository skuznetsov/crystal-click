import unittest
from unittest.mock import patch

import mergetree_rowbinary_server as server


def report():
    sample = dict(server_ns=10, wall_ns=20, read_rows=4, read_bytes=36, result_rows=4)
    pair = dict(order=["RowBinary", "Null"], RowBinary=sample.copy(), Null=sample.copy())
    result = dict(sql_type="UInt8", rows=4, bytes=4, oracle_sha256="a" * 64,
                  files_sha256="b" * 64, samples=[pair])
    return dict(format=1, server_version="26.12.3.7", server_revision="d" * 40, server_sha256="c" * 64,
                cases=["uint8"], rows=4, samples=1, warmups=0, results={"uint8": result})


class ServerReportTests(unittest.TestCase):
    def test_valid_report(self):
        self.assertEqual(server.validate_report(report())["rows"], 4)

    def test_reject_bad_evidence(self):
        for field, value in (("read_rows", 0), ("read_bytes", 0), ("result_rows", 3), ("server_ns", 0)):
            data = report()
            data["results"]["uint8"]["samples"][0]["RowBinary"][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                server.validate_report(data)

    def test_reject_missing_pair_or_order(self):
        data = report()
        data["results"]["uint8"]["samples"][0]["order"].reverse()
        with self.assertRaises(ValueError):
            server.validate_report(data)
        data = report()
        data["results"]["uint8"]["samples"].clear()
        with self.assertRaises(ValueError):
            server.validate_report(data)

    def test_request_checks_http_error(self):
        with patch.object(server.http.client, "HTTPConnection") as connection:
            response = connection.return_value.getresponse.return_value
            response.status = 500
            response.read.return_value = b"failure"
            with self.assertRaises(ValueError):
                server.request(12345, "SELECT 1")
            connection.return_value.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
