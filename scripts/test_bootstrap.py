"""Tests of scripts/bootstrap.py's prices phase (make test): the gateway's sync of model data asked
for again after one that failed, and the Azure models that waited for a price.

The gateway and the aggregator are stand-ins, and so is pacod-ap's gw_bootstrap, which the tools
image does not hold: the phase uses its API client, its env files and ensure_azure.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
FAILED = {"id": "run_1", "job": "catalog_sync", "finished_at": "t", "ok": False, "message": "401 Unauthorized"}
WORKED = {"id": "run_2", "job": "catalog_sync", "finished_at": "t", "ok": True, "message": "",
          "result": {"counts": {"unchanged": 1, "applied": 27}}}
CHECKED = [{"id": "azure", "checked_at": "t"}, {"id": "openai", "checked_at": "t"}]


def load():
    """scripts/bootstrap.py with a stand-in for gw_bootstrap."""
    gw = types.ModuleType("gw_bootstrap")
    gw.SERVICES = []
    gw.Api = object
    gw.short = str
    gw.env = {"AZURE_OPENAI_ENDPOINT": "https://example.openai.azure.com", "PGW_AGGREGATOR_TOKEN": "t",
              "CMS_ADMIN_TOKEN": "c"}
    gw.read_env = lambda path: dict(gw.env)
    gw.ensure_azure = mock.Mock()
    spec = importlib.util.spec_from_file_location("bootstrap_under_test", HERE / "bootstrap.py")
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    with mock.patch.dict(sys.modules, {"gw_bootstrap": gw}), \
            mock.patch.dict(os.environ, {"PACOD_ID_ISSUER": "http://id.test"}), \
            mock.patch.object(sys, "path", list(sys.path)):
        spec.loader.exec_module(module)
    return module, gw


class Gateway:
    """The management API: its syncs, newest first, and those that a request adds, one a poll."""

    def __init__(self, runs, after=(), job=None, job_status=200, run_status=202):
        self.runs, self.after = list(runs), list(after)
        self.job = {"enabled": True, "source": "pacod_aggregator", "sync": {"aggregator": {"token": True}},
                    **(job or {})}
        self.job_status, self.run_status, self.asked = job_status, run_status, 0

    def try_call(self, method, path, body=None):
        if (method, path) == ("GET", "/price-job"):
            return self.job_status, self.job
        if (method, path) == ("POST", "/price-job/run"):
            self.asked += 1
            return self.run_status, None
        assert method == "GET" and path.startswith("/price-job/runs?job=sync"), (method, path)
        if self.asked and self.after:
            self.runs.insert(0, self.after.pop(0))
        return 200, list(self.runs)


class PricesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.b, self.gw = load()
        self.now = 0.0
        clock = types.SimpleNamespace(monotonic=lambda: self.now, sleep=self.sleep)
        patch = mock.patch.object(self.b, "time", clock)
        patch.start()
        self.addCleanup(patch.stop)
        self.vendors = [CHECKED]
        self.gw.request = mock.Mock(side_effect=self.aggregator)
        self.b.cms_models = mock.Mock()
        self.b.PRODUCTS = {"id", "gw", "agg"}

    def sleep(self, seconds: float) -> None:
        self.now += seconds

    def aggregator(self, method, url, token=None):
        """What the aggregator says of its vendors, one answer a call, the last one from then on."""
        self.assertEqual((method, token), ("GET", "t"))
        return 200, self.vendors.pop(0) if len(self.vendors) > 1 else self.vendors[0], {}

    def prices(self, api: Gateway) -> str:
        self.gw.admin_api = lambda *a: api
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.b.prices()
        return out.getvalue()

    def test_a_failed_sync_is_asked_for_again_and_azure_tried_again(self) -> None:
        api = Gateway([FAILED], [WORKED])
        said = self.prices(api)
        self.assertEqual(api.asked, 1)
        self.assertIn("synced (27 applied, 1 unchanged)", said)
        self.gw.ensure_azure.assert_called_once_with(api)
        self.b.cms_models.assert_not_called()

    def test_a_gateway_that_never_synced_is_asked(self) -> None:
        api = Gateway([], [WORKED])
        self.prices(api)
        self.assertEqual(api.asked, 1)

    def test_a_sync_that_worked_is_left_alone(self) -> None:
        api = Gateway([WORKED, FAILED])
        self.prices(api)
        self.assertEqual((api.asked, self.now), (0, 0))
        self.gw.ensure_azure.assert_not_called()

    def test_a_file_or_one_models_sync_is_not_the_sync(self) -> None:
        api = Gateway([{**WORKED, "id": "run_9", "job": "catalog_file"}, {**WORKED, "id": "run_8", "models": ["mdl_1"]}, FAILED],
                      [WORKED])
        self.prices(api)
        self.assertEqual(api.asked, 1)

    def test_it_waits_for_the_run_it_asked_for(self) -> None:
        api = Gateway([FAILED], [{**WORKED, "finished_at": None, "ok": None}])
        api.try_call = mock.Mock(side_effect=api.try_call)
        real = self.sleep

        def finish(seconds: float) -> None:
            real(seconds)
            if self.now >= 10:
                api.runs[0] = WORKED

        self.b.time.sleep = finish
        self.assertIn("synced", self.prices(api))
        self.assertGreaterEqual(self.now, 10)

    def test_the_lists_are_waited_for_first(self) -> None:
        self.vendors = [[{"id": "azure"}], [{"id": "azure"}], CHECKED]
        api = Gateway([FAILED], [WORKED])
        self.prices(api)
        self.assertEqual((api.asked, self.now), (1, 4))

    def test_lists_that_do_not_come_do_not_stop_it(self) -> None:
        self.vendors = [[{"id": "azure"}]]
        api = Gateway([FAILED], [WORKED])
        self.assertIn("has not read every vendor's list yet", self.prices(api))
        self.assertEqual((api.asked, self.now), (1, self.b.LISTS_SECONDS))

    def test_no_sync_in_time_is_said(self) -> None:
        self.assertIn(f"no sync after {self.b.SYNC_SECONDS} s", self.prices(Gateway([FAILED])))
        self.gw.ensure_azure.assert_not_called()

    def test_a_sync_that_fails_again_is_said(self) -> None:
        said = self.prices(Gateway([FAILED], [{**FAILED, "id": "run_2", "message": "timed out"}]))
        self.assertIn("the sync failed: timed out", said)
        self.gw.ensure_azure.assert_not_called()

    def test_a_refused_request_is_said(self) -> None:
        self.assertIn("refused a sync (403", self.prices(Gateway([FAILED], run_status=403)))

    def test_nothing_is_asked_where_the_gateway_does_not_sync_from_the_aggregator(self) -> None:
        for what, api in {
            "switched off": Gateway([FAILED], job={"enabled": False}),
            "another source": Gateway([FAILED], job={"source": "openrouter"}),
            "no token": Gateway([FAILED], job={"sync": {"aggregator": {"token": False}}}),
            "an older gateway": Gateway([FAILED], job_status=404),
        }.items():
            with self.subTest(what):
                self.assertIn("left as it is", self.prices(api))
                self.assertEqual(api.asked, 0)

    def test_without_azure_only_the_sync(self) -> None:
        self.gw.env["AZURE_OPENAI_ENDPOINT"] = ""
        api = Gateway([FAILED], [WORKED])
        self.prices(api)
        self.assertEqual(api.asked, 1)
        self.gw.ensure_azure.assert_not_called()

    def test_the_studio_gets_its_models_again(self) -> None:
        self.b.PRODUCTS = {"id", "gw", "agg", "cms"}
        self.prices(Gateway([FAILED], [WORKED]))
        self.b.cms_models.assert_called_once_with("c")

    def test_the_phase_needs_the_gateway_and_the_aggregator_only(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.b.OUT = Path(folder.name) / "bootstrap.env"
        self.b.prices = mock.Mock()
        for products, calls in (({"id", "gw", "agg"}, 1), ({"id", "gw", "ap"}, 0), ({"id", "agg"}, 0)):
            with self.subTest(products), mock.patch.object(sys, "argv", ["bootstrap.py", "prices"]):
                self.b.prices.reset_mock()
                self.b.PRODUCTS = products
                self.b.main()
                self.assertEqual(self.b.prices.call_count, calls)


class MockPrices(unittest.TestCase):
    """The mock models' prices, pinned while pacod-aggregator does not run."""

    def setUp(self) -> None:
        self.b, self.gw = load()
        self.gw.pin_price = mock.Mock()
        self.job = {"enabled": True, "source": "pacod_aggregator"}
        self.api = mock.Mock()
        self.api.try_call.side_effect = lambda method, path: (200, self.job)
        self.api.items.side_effect = {
            "/providers": [{"id": "p1", "name": "mock-gemini"}, {"id": "p2", "name": "mock-openai"},
                           {"id": "p3", "name": "gemini"}],
            "/models": [{"id": "m1", "provider_id": "p1"}, {"id": "m2", "provider_id": "p2"},
                        {"id": "m3", "provider_id": "p3"}],
        }.get

    def pin(self) -> list:
        with contextlib.redirect_stdout(io.StringIO()):
            self.b.pin_mock_prices(self.api)
        return [c.args[1:] for c in self.gw.pin_price.call_args_list]

    def test_only_the_mock_models_a_list_would_price(self) -> None:
        # mock-openai's are pinned in pacod-ap's configuration; gemini is a real provider.
        self.assertEqual(self.pin(), [("m1", True)])

    def test_a_sync_switched_off_confirms_nothing_either(self) -> None:
        self.job = {"enabled": False, "source": "openrouter"}
        self.assertEqual(self.pin(), [("m1", True)])

    def test_another_source_keeps_the_prices(self) -> None:
        self.job["source"] = "openrouter"
        self.assertEqual(self.pin(), [])

    def test_an_older_pacod_ap_has_no_pins(self) -> None:
        del self.gw.pin_price
        with contextlib.redirect_stdout(io.StringIO()):
            self.b.pin_mock_prices(self.api)
        self.api.items.assert_not_called()


if __name__ == "__main__":
    unittest.main()
