import sys
import tempfile
import unittest
import json
import base64
import io
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"bin"))
import vlm_skill as v

class SchemaTests(unittest.TestCase):
    def test_categorical_schema(self):
        schema = {"type":"object","additionalProperties":False,"required":["mouth_state"],
                  "properties":{"mouth_state":{"type":"string","enum":["open","unknown"]}}}
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/"schema.json"
            p.write_text(json.dumps(schema))
            self.assertEqual(v.read_schema(p), schema)
        self.assertEqual(v.validate_schema_result({"mouth_state":"unknown"},schema),{"mouth_state":"unknown"})
        for bad in ({}, {"mouth_state":"closed"}, {"mouth_state":"open","extra":1}):
            with self.assertRaises(ValueError):
                v.validate_schema_result(bad,schema)

    def test_exact_resize(self):
        try:
            from PIL import Image
        except ImportError:
            self.skipTest("Pillow not installed")
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp)/"crop.png"
            Image.new("RGB",(56,56),(120,50,30)).save(p)
            encoded,meta=v.preprocess_image(p,0,384)
            self.assertEqual(meta["original_size"],[56,56])
            self.assertEqual(meta["processed_size"],[384,384])
            self.assertEqual(Image.open(io.BytesIO(base64.b64decode(encoded))).size,(384,384))

if __name__=="__main__":
    unittest.main()
