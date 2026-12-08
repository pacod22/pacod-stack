"""Tests of scripts/id-apps.py (make test): bundles of id-apps/ merged into pacod-id's configuration.

Each test makes a pacod-stack home of its own (the real config/pacod-id.toml, the names of a
rendered .state/env) and one or more bundles of a neutral application, example-app.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import shutil
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
# id-apps.py by its path (its name is not a module's); registered first, as dataclasses need.
spec = importlib.util.spec_from_file_location("id_apps", HERE / "id-apps.py")
assert spec and spec.loader
id_apps = importlib.util.module_from_spec(spec)
sys.modules["id_apps"] = id_apps
spec.loader.exec_module(id_apps)

SECRET = "s" * 40
CLIENTS = """\
# The example application's sign-in (a comment may say ${ANYTHING}).
[[client]]
id = "example-ui"
realm = "pacod"
kind = "confidential"
secret_env = "EXAMPLE_UI_SECRET"
redirect_uris = ["http://10.0.0.20:8090/auth/callback"]
audience = "example-app"

[[client]]
id = "example-service"
realm = "pacod"
kind = "service"
product = "example"
secret_env = "EXAMPLE_SERVICE_SECRET"
audience = "example-app"
"""
SECRETS = f"EXAMPLE_UI_SECRET={SECRET}\nEXAMPLE_SERVICE_SECRET={SECRET}\n"


class IdAppsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.home = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.home)
        (self.home / "config").mkdir()
        shutil.copy(HERE.parent / "config" / "pacod-id.toml", self.home / "config")
        env = self.home / ".state" / "env"
        env.mkdir(parents=True)
        (env / "id.container.env").write_text("PID_KEK=x\nPACOD_WEB_CLIENT_SECRET=y\n")
        (env / "id.env").write_text("PID_LOG=info\n")

    def bundle(self, app: str = "example-app", clients: str = CLIENTS, secrets: str | None = SECRETS) -> Path:
        d = self.home / "id-apps" / app
        d.mkdir(parents=True)
        (d / "clients.toml").write_text(clients)
        if secrets is not None:
            (d / "secrets.env").write_text(secrets)
            os.chmod(d / "secrets.env", 0o600)
        return d

    def run_it(self) -> tuple[int, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = id_apps.main(["id-apps.py", str(self.home)])
        said = out.getvalue() + err.getvalue()
        self.assertNotIn(SECRET, said)
        return code, said

    def refused(self, says: str) -> None:
        code, said = self.run_it()
        self.assertEqual(code, 1, said)
        self.assertIn(says, said)
        self.assertFalse((self.home / ".state" / "pacod-id.toml.new").exists())
        self.assertFalse((self.home / ".state" / "env" / "id-apps.env.new").exists())

    # ---- taken ----

    def test_a_bundle_is_appended_with_its_secrets(self) -> None:
        self.bundle()
        code, said = self.run_it()
        self.assertEqual(code, 0, said)
        self.assertIn("example-app (2 clients)", said)
        merged = self.home / ".state" / "pacod-id.toml.new"
        self.assertEqual(merged.stat().st_mode & 0o777, 0o644)
        data = tomllib.loads(merged.read_text())
        ids = [c["id"] for c in data["client"]]
        self.assertIn("pacod-web", ids)
        self.assertEqual(ids[-2:], ["example-ui", "example-service"])
        env = self.home / ".state" / "env" / "id-apps.env.new"
        self.assertEqual(env.stat().st_mode & 0o777, 0o600)
        self.assertEqual(id_apps.read_env(env), {"EXAMPLE_UI_SECRET": SECRET, "EXAMPLE_SERVICE_SECRET": SECRET})

    def test_without_bundles_the_configuration_is_the_stacks(self) -> None:
        code, said = self.run_it()
        self.assertEqual(code, 0, said)
        merged = (self.home / ".state" / "pacod-id.toml.new").read_text()
        self.assertEqual(merged, (self.home / "config" / "pacod-id.toml").read_text().rstrip("\n") + "\n")

    def test_a_client_without_a_secret_needs_no_secrets_file(self) -> None:
        public = '[[client]]\nid = "example-cli"\nrealm = "pacod"\nkind = "public"\n'
        public += 'redirect_uris = ["http://127.0.0.1:9999/cb"]\naudience = "example-app"\n'
        self.bundle(clients=public, secrets=None)
        self.assertEqual(self.run_it()[0], 0)

    # ---- refused ----

    def test_a_client_id_of_the_stack_is_refused(self) -> None:
        self.bundle(clients=CLIENTS.replace('"example-ui"', '"pacod-web"'))
        self.refused("client pacod-web is already in config/pacod-id.toml")

    def test_a_client_id_of_another_bundle_is_refused(self) -> None:
        self.bundle()
        other = CLIENTS.replace("example-service", "other-service").replace("EXAMPLE_", "OTHER_")
        self.bundle("other-app", other, SECRETS.replace("EXAMPLE_", "OTHER_"))
        self.refused("client example-ui is already in id-apps/example-app")

    def test_an_environment_value_outside_comments_is_refused(self) -> None:
        self.bundle(clients=CLIENTS.replace("http://10.0.0.20:8090", "${PID_KEK}"))
        self.refused("clients.toml:7: ${...} is filled in from pacod-id's environment")

    def test_anything_but_clients_is_refused(self) -> None:
        self.bundle(clients='self_signup = true\n' + CLIENTS)
        self.refused("holds self_signup: a bundle is [[client]] tables alone")

    def test_a_realm_of_its_own_is_refused(self) -> None:
        self.bundle(clients=CLIENTS + '\n[[realm]]\nname = "x"\n')
        self.refused("holds realm")

    def test_a_bundle_without_clients_is_refused(self) -> None:
        self.bundle(clients="# nothing yet\n", secrets=None)
        self.refused("holds no [[client]] tables")

    def test_an_unknown_realm_is_refused(self) -> None:
        self.bundle(clients=CLIENTS.replace('realm = "pacod"', 'realm = "other"', 1))
        self.refused("its realm 'other' is not one of the stack's (pacod)")

    def test_opening_sign_ups_is_refused(self) -> None:
        self.bundle(clients=CLIENTS.replace('kind = "confidential"', 'kind = "confidential"\nself_signup = true'))
        self.refused("would let anyone sign up")

    def test_speaking_for_pacod_id_is_refused(self) -> None:
        self.bundle(clients=CLIENTS.replace('product = "example"', 'product = "id"'))
        self.refused("speaks for pacod-id itself")

    def test_a_bad_application_name_is_refused(self) -> None:
        self.bundle(app="Example_App")
        self.refused("an application's name is lowercase letters")

    def test_secret_names_are_kept_to_their_own(self) -> None:
        for name, says in [
            ("EXAMPLE_UI_KEY", "must be a name in capitals ending in _SECRET"),
            ("PID_UI_SECRET", "not one of pacod-id's own"),
            ("PACOD_WEB_CLIENT_SECRET", "already set by the stack or a bundle"),
        ]:
            with self.subTest(name=name):
                shutil.rmtree(self.home / "id-apps", ignore_errors=True)
                self.bundle(
                    clients=CLIENTS.replace('"EXAMPLE_UI_SECRET"', f'"{name}"'),
                    secrets=SECRETS.replace("EXAMPLE_UI_SECRET", name),
                )
                self.refused(says)

    def test_two_bundles_do_not_share_a_secret(self) -> None:
        self.bundle()
        other = CLIENTS.replace("example-", "other-").replace("EXAMPLE_SERVICE", "OTHER_SERVICE")
        self.bundle("other-app", other, SECRETS.replace("EXAMPLE_SERVICE", "OTHER_SERVICE"))
        self.refused("secret_env EXAMPLE_UI_SECRET is already set by the stack or a bundle")

    def test_the_secrets_file_holds_the_bundles_own_secrets(self) -> None:
        for secrets, says in [
            (None, "no secrets.env for EXAMPLE_SERVICE_SECRET, EXAMPLE_UI_SECRET"),
            (f"EXAMPLE_UI_SECRET={SECRET}\n", "lacks EXAMPLE_SERVICE_SECRET"),
            (SECRETS + f"PATH={SECRET}\n", "names PATH, which none of its clients does"),
            (SECRETS.replace(SECRET, "short", 1), "must have at least 32 characters"),
            (SECRETS.replace(SECRET, "$" + SECRET, 1), "must have at least 32 characters"),
        ]:
            with self.subTest(secrets=secrets and secrets[:30]):
                shutil.rmtree(self.home / "id-apps", ignore_errors=True)
                self.bundle(secrets=secrets)
                self.refused(says)

    def test_bad_toml_is_refused(self) -> None:
        self.bundle(clients='[[client]]\nid = "example-ui\n')
        self.refused("id-apps/example-app/clients.toml is not TOML")

    # ---- warned of ----

    def test_sharing_a_product_or_audience_is_warned_of(self) -> None:
        shared = CLIENTS.replace('product = "example"', 'product = "pacod"').replace(
            'audience = "example-app"', 'audience = "pacod-api"'
        )
        self.bundle(clients=shared)
        code, said = self.run_it()
        self.assertEqual(code, 0, said)
        self.assertIn("speaks for the product pacod, as the stack's clients do", said)
        self.assertIn("its tokens are for pacod-api", said)

    # ---- a deployment's pacod-id.toml (README: Deployments) ----

    def deployment(self, text: str) -> None:
        path = self.home / "deployment-pacod-id.toml"
        path.write_text(text)
        old = id_apps.DEPLOYMENT
        id_apps.DEPLOYMENT = path
        self.addCleanup(setattr, id_apps, "DEPLOYMENT", old)

    def merged(self) -> dict:
        code, said = self.run_it()
        self.assertEqual(code, 0, said)
        return tomllib.loads((self.home / ".state" / "pacod-id.toml.new").read_text())

    def test_a_deployment_changes_the_stacks_realm(self) -> None:
        self.deployment(
            '# The stack realm, as this platform runs it.\n[[realm]]\nname = "pacod"\nbrand = "kb"\n'
            'self_signup = true\nterms_url = "https://example.com/terms"\n'
            'google = { client_id = "${EXAMPLE_GOOGLE_CLIENT_ID}", secret_env = "PID_GOOGLE_SECRET_EXAMPLE" }\n'
        )
        data = self.merged()
        realm = next(r for r in data["realm"] if r["name"] == "pacod")
        self.assertEqual(realm["brand"], "kb")
        self.assertIs(realm["self_signup"], True)
        self.assertEqual(realm["terms_url"], "https://example.com/terms")
        self.assertEqual(realm["google"]["secret_env"], "PID_GOOGLE_SECRET_EXAMPLE")
        # The keys it does not set stay the stack's, and so do the clients.
        self.assertEqual(realm["locales"], ["en", "bg", "de", "ru"])
        self.assertIn("pacod-web", [c["id"] for c in data["client"]])
        self.assertEqual(len(data["realm"]), 1)

    def test_a_deployment_adds_realms_and_clients_that_bundles_may_use(self) -> None:
        self.deployment(
            '[[realm]]\nname = "second"\nissuer = "${SECOND_ISSUER}"\nbrand = "shop"\n'
            'locales = ["en"]\ndefault_locale = "en"\nself_signup = true\n\n'
            '[[client]]\nid = "second-web"\nrealm = "second"\nkind = "confidential"\n'
            'secret_env = "SECOND_WEB_SECRET"\nredirect_uris = ["${SECOND_ORIGIN}/auth/callback"]\naudience = "pacod-api"\n'
        )
        self.bundle(clients=CLIENTS.replace('realm = "pacod"', 'realm = "second"', 1))
        data = self.merged()
        self.assertEqual([r["name"] for r in data["realm"]], ["pacod", "second"])
        ids = [c["id"] for c in data["client"]]
        self.assertEqual(ids[-3:], ["second-web", "example-ui", "example-service"])

    def test_a_bundle_cannot_take_a_deployment_clients_secret(self) -> None:
        self.deployment(
            '[[client]]\nid = "second-web"\nrealm = "pacod"\nkind = "confidential"\n'
            'secret_env = "EXAMPLE_UI_SECRET"\nredirect_uris = ["https://example.com/cb"]\naudience = "x"\n'
        )
        self.bundle()
        self.refused("secret_env EXAMPLE_UI_SECRET is already set by the stack or a bundle")

    def test_a_deployment_keeps_to_realms_and_clients(self) -> None:
        for text, says in [
            ('self_signup = true\n', "holds self_signup: [[realm]] and [[client]] tables alone"),
            ('[server]\nport = 1\n', "holds server: [[realm]] and [[client]] tables alone"),
            ('[[client]]\nid = "pacod-web"\nrealm = "pacod"\nkind = "public"\n', "client pacod-web is already the stack's"),
            ('[[realm]]\nname = "pacod"\nbrand = "kb"\n[[realm]]\nname = "pacod"\nbrand = "cms"\n', "two [[realm]] tables named pacod"),
            ('[[client]]\nid = "a"\nrealm = "pacod"\n[[client]]\nid = "a"\nrealm = "pacod"\n', "a realm or a client id appears twice"),
            ('[[realm]]\nname = "pacod"\nbrand = "kb\n', "is not TOML"),
        ]:
            with self.subTest(text=text[:40]):
                self.deployment(text)
                self.refused(says)

    def test_a_back_channel_logout_and_an_open_secrets_file_are_warned_of(self) -> None:
        d = self.bundle(
            clients=CLIENTS.replace(
                'audience = "example-app"\n', 'audience = "example-app"\nbackchannel_logout_uri = "http://10.0.0.20:8090/bc"\n', 1
            )
        )
        os.chmod(d / "secrets.env", 0o644)
        code, said = self.run_it()
        self.assertEqual(code, 0, said)
        self.assertIn("back-channel logout address", said)
        self.assertIn("chmod 600", said)


if __name__ == "__main__":
    unittest.main()
