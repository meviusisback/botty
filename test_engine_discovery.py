"""Regression tests for local agent engine / subscription discovery.

The panel used to show one empty "openai" provider for Hermes because it read
only .env API keys: subscriptions live in auth.json. OMP's model_cache table
also changed columns, and OpenCode/Pi were not listed as engines at all.
"""
import json
import os
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import botty_backend

# The omp provider-discovery tests below exercise a models.yml parser that the
# backend imports lazily. Without PyYAML that path degrades to "no providers",
# so a missing dependency must FAIL here by name instead of slipping past as a
# bare assertion about an empty set (a skip would read as a pass).
try:
    import yaml as _yaml  # noqa: F401
    _YAML_AVAILABLE = True
except Exception:  # pragma: no cover - dependency guard
    _YAML_AVAILABLE = False


class TestEngineList(unittest.TestCase):
    def test_all_local_engines_are_exposed(self):
        engines = botty_backend.get_agent_engines()["engines"]
        ids = [e["id"] for e in engines]
        self.assertEqual(ids, ["omarchy-default", "hermes", "omp", "opencode", "pi", "claude", "codex"])

    def test_all_listed_engines_can_be_selected(self):
        for engine in botty_backend.ENGINE_IDS:
            with mock.patch.object(botty_backend, "save_config"):
                with mock.patch.object(botty_backend, "get_status", return_value={"state": "idle"}):
                    with mock.patch.object(botty_backend, "set_status"):
                        result = botty_backend.set_active_engine(engine)
            self.assertTrue(result["ok"], (engine, result))


class TestSubscriptionProviders(unittest.TestCase):
    def test_auth_json_credential_pool_is_read_without_values(self):
        with tempfile.TemporaryDirectory() as d:
            auth = Path(d) / "auth.json"
            auth.write_text(json.dumps({
                "credential_pool": {"opencode-go": {"secret": "do-not-show"},
                                    "copilot": {"token": "also-secret"}},
                "providers": {},
            }), encoding="utf-8")
            with mock.patch.object(botty_backend, "HERMES_PROFILE_AUTH_FILE", auth):
                with mock.patch.object(botty_backend, "HERMES_AUTH_FILE", Path(d) / "missing.json"):
                    with mock.patch.object(botty_backend, "HERMES_PROFILE_MODEL_CACHE", Path(d) / "missing.json"):
                        with mock.patch.object(botty_backend, "HERMES_DIR", Path(d)):
                            ids = botty_backend._hermes_subscription_provider_ids()
        self.assertIn("opencode-go", ids)
        self.assertIn("copilot", ids)
        self.assertFalse(any("secret" in str(x) or "token" in str(x) for x in ids))


class TestOnlyActiveSubscriptions(unittest.TestCase):
    def test_hermes_ignores_catalogue_only_providers(self):
        with tempfile.TemporaryDirectory() as d:
            auth = Path(d) / "auth.json"
            auth.write_text(json.dumps({"credential_pool": {"copilot": {}}}), encoding="utf-8")
            cache = Path(d) / "cache.json"
            cache.write_text(json.dumps({
                "copilot": {"models": ["a"]},
                "copilot-acp": {"models": ["b"]},
                "custom:http://x/v1#abc": {"models": ["c"]},
            }), encoding="utf-8")
            with mock.patch.object(botty_backend, "HERMES_PROFILE_AUTH_FILE", auth):
                with mock.patch.object(botty_backend, "HERMES_AUTH_FILE", Path(d) / "missing.json"):
                    with mock.patch.object(botty_backend, "HERMES_DIR", Path(d)):
                        with mock.patch.object(botty_backend, "HERMES_PROFILE_MODEL_CACHE", cache):
                            with mock.patch.object(botty_backend, "HERMES_CONFIG_FILE", Path(d) / "none.yaml"):
                                result = botty_backend.get_dynamic_engine_models("hermes")
        ids = [p["id"] for p in result["providers"]]
        self.assertEqual(ids, ["copilot"])

    def test_omp_ignores_catalogue_only_providers(self):
        with tempfile.TemporaryDirectory() as d:
            db = Path(d) / "agent.db"
            conn = sqlite3.connect(str(db))
            conn.execute("CREATE TABLE auth_credentials (provider TEXT, disabled_cause TEXT)")
            conn.execute("INSERT INTO auth_credentials VALUES (?,?)", ("commandcode", None))
            conn.execute("CREATE TABLE model_cache (provider_id TEXT, updated_at INTEGER, models TEXT)")
            for provider in ("commandcode", "opencode-go", "groq", "openrouter"):
                conn.execute("INSERT INTO model_cache VALUES (?,?,?)",
                             (provider, 1, json.dumps([{"id": "m", "name": "M"}])))
            conn.commit()
            conn.close()
            with mock.patch.object(botty_backend, "OMP_AGENT_DIR", Path(d)):
                with mock.patch.object(botty_backend, "OMP_DIR", Path(d)):
                    with mock.patch.object(botty_backend, "OMP_MODELS_DB", db):
                        with mock.patch.object(botty_backend, "OMP_CONFIG_FILE", Path(d) / "none.yml"):
                            result = botty_backend.get_dynamic_engine_models("omp")
        ids = [p["id"] for p in result["providers"]]
        self.assertEqual(ids, ["commandcode"])


class TestOmpModelCacheSchema(unittest.TestCase):
    def test_current_provider_id_schema_is_parsed(self):
        # The provider set comes from _omp_active_provider_ids() (live agent.db /
        # models.yml), so the fixture pins it: on a host whose live OMP state has
        # no opencode-go credential, the schema test would otherwise pass/fail
        # for the wrong reason.
        with mock.patch.object(botty_backend, "_omp_active_provider_ids",
                               return_value={"opencode-go"}), \
 tempfile.TemporaryDirectory() as d:
            db = Path(d) / "models.db"
            conn = sqlite3.connect(str(db))
            conn.execute("CREATE TABLE model_cache (provider_id TEXT, version INTEGER, "
                         "materialization_policy TEXT, updated_at INTEGER, models TEXT)")
            conn.execute("INSERT INTO model_cache VALUES (?,?,?,?,?)",
                         ("opencode-go:models-v3:abc", 1, "", 1,
                          json.dumps([{"id": "deepseek-v4-flash", "name": "DeepSeek V4 Flash"}])))
            conn.commit()
            conn.close()
            with mock.patch.object(botty_backend, "OMP_MODELS_DB", db):
                with mock.patch.object(botty_backend, "OMP_CONFIG_FILE", Path(d) / "config.yml"):
                    result = botty_backend.get_dynamic_engine_models("omp")
        providers = {p["id"]: p for p in result["providers"]}
        self.assertIn("opencode-go", providers)
        self.assertIn("opencode-go/deepseek-v4-flash",
                      [m["id"] for m in providers["opencode-go"]["models"]])


class TestOtherEngineCaches(unittest.TestCase):
    def test_opencode_uses_its_local_model_cache(self):
        with tempfile.TemporaryDirectory() as d:
            cache = Path(d) / "models.json"
            cache.write_text(json.dumps({"opencode-go": {
                "models": {"deepseek-v4-flash": {"name": "DeepSeek V4 Flash"}}}}), encoding="utf-8")
            config = Path(d) / "config.json"
            config.write_text(json.dumps({"provider": {"opencode-go": {}}}), encoding="utf-8")
            with mock.patch.object(botty_backend, "OPENCODE_CONFIG_FILE", config):
                with mock.patch.object(botty_backend, "OPENCODE_AUTH_FILE", Path(d) / "auth.json"):
                    with mock.patch.object(botty_backend, "OPENCODE_MODELS_CACHE", cache):
                        result = botty_backend.get_dynamic_engine_models("opencode")
        self.assertEqual(result["providers"][0]["id"], "opencode-go")
        self.assertEqual(result["providers"][0]["models"][0]["id"],
                         "opencode-go/deepseek-v4-flash")

    def test_pi_uses_its_model_store(self):
        with tempfile.TemporaryDirectory() as d:
            store = Path(d) / "models-store.json"
            store.write_text(json.dumps({"opencode-go": {
                "models": [{"id": "deepseek-v4.1-flash", "name": "DeepSeek V4.1 Flash"}]}}),
                encoding="utf-8")
            with mock.patch.object(botty_backend, "PI_SETTINGS_FILE", Path(d) / "settings.json"):
                with mock.patch.object(botty_backend, "PI_AUTH_FILE", Path(d) / "auth.json"):
                    with mock.patch.object(botty_backend, "PI_MODELS_STORE", store):
                        result = botty_backend.get_dynamic_engine_models("pi")
        self.assertEqual(result["providers"][0]["models"][0]["id"],
                         "opencode-go/deepseek-v4.1-flash")


class TestOmpCustomProviderCredentials(unittest.TestCase):
    """A models.yml `apiKey` names an environment variable; a literal key is not read.

    The braced form used to be sliced one character short: `key[4:-1]` on
    `{env:MY_KEY}` produced `:MY_KEY`, so a provider configured exactly as
    documented was looked up under a name nobody sets and silently vanished from
    the catalog.
    """

    def setUp(self):
        if not _YAML_AVAILABLE:
            self.fail("PyYAML is required to exercise the omp models.yml discovery path; "
                      "install it (Arch: python-yaml). Without it the backend silently "
                      "reports no custom providers, and a skipped test would read as a pass.")

    def _discovered(self, api_key, env):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "models.yml").write_text(
                "providers:\n  custom-one:\n    apiKey: " + json.dumps(api_key) + "\n",
                encoding="utf-8")
            with mock.patch.object(botty_backend, "OMP_DIR", root):
                with mock.patch.object(botty_backend, "OMP_AGENT_DIR", root / "agent"):
                    with mock.patch.dict(os.environ, env, clear=False):
                        return botty_backend._omp_active_provider_ids()

    def test_braced_env_form_is_discovered(self):
        self.assertEqual(self._discovered("{env:MY_KEY}", {"MY_KEY": "value"}), {"custom-one"})

    def test_bare_env_name_form_is_discovered(self):
        self.assertEqual(self._discovered("MY_KEY", {"MY_KEY": "value"}), {"custom-one"})

    def test_unset_or_empty_variable_drops_the_provider(self):
        self.assertEqual(self._discovered("{env:BOTTY_TEST_UNSET_KEY}", {}), set())
        self.assertEqual(self._discovered("{env:BOTTY_TEST_EMPTY_KEY}",
                                          {"BOTTY_TEST_EMPTY_KEY": ""}), set())

    def test_literal_key_is_not_read_as_a_name(self):
        self.assertEqual(self._discovered("***", {"***": "value"}), set())

    def test_malformed_tokens_are_rejected(self):
        for token in ("{env:}", "{env:   }", "{env:MY-KEY}", "{env}", "{MY_KEY}",
                      "{env:MY_KEY", ""):
            with self.subTest(token=token):
                self.assertEqual(self._discovered(token, {"MY-KEY": "v", "MY_KEY": "v"}), set())


if __name__ == "__main__":
    unittest.main()
