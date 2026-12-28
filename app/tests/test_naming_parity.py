import json
from pathlib import Path

from credential_app.naming import derive

VECTORS = Path(__file__).resolve().parents[2] / "tests" / "vectors" / "secret_names.json"


def test_naming_matches_shared_vectors():
    vectors = json.loads(VECTORS.read_text())
    assert vectors, "vectors file is empty"
    for v in vectors:
        n = derive(v["username"])
        assert (n.secret_name, n.user_slug, n.hash6) == (v["secret_name"], v["user_slug"], v["hash6"]), v["username"]
