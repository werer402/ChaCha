import pathlib
import tempfile
import unittest
from unittest.mock import patch

from app.llm_config import LlmConfigStore


class LocalQwenConfigTests(unittest.TestCase):
    def test_local_default_needs_no_key(self):
        with tempfile.TemporaryDirectory() as folder, patch.dict("os.environ", {}, clear=True):
            store = LlmConfigStore(pathlib.Path(folder) / ".env")
            self.assertEqual(store.base_url, "http://127.0.0.1:8081/v1")
            self.assertEqual(store.model, "qwen3")
            self.assertFalse(store.has_valid_key)
            self.assertTrue(store.configured)

    def test_local_launcher_overrides_saved_provider_and_preserves_sms(self):
        with tempfile.TemporaryDirectory() as folder:
            path = pathlib.Path(folder) / ".env"
            path.write_text("CHACHA_LLM_BASE_URL=https://api.deepseek.example/v1\nCHACHA_LLM_MODEL=old-model\nCHACHA_LLM_API_KEY=old-key\nCHACHA_SMS_MODE=demo\n")
            with patch.dict("os.environ", {"CHACHA_MODEL_BASE_URL": "http://127.0.0.1:8081/v1",
                                          "CHACHA_MODEL_NAME": "qwen3", "CHACHA_MODEL_API_KEY": ""}, clear=True):
                store = LlmConfigStore(path)
                self.assertEqual(store.base_url, "http://127.0.0.1:8081/v1")
                self.assertEqual(store.api_key, "")
                store.update(api_key="", persist_to_env=True)
            with patch.dict("os.environ", {}, clear=True):
                restored = LlmConfigStore(path)
                self.assertEqual(restored.base_url, "http://127.0.0.1:8081/v1")
                self.assertTrue(restored.configured)
                self.assertIn("CHACHA_SMS_MODE=demo", path.read_text())
                self.assertNotIn("old-key", path.read_text())
