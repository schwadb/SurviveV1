"""download/drug_reference.sh — against a manifest and partition served from disk."""
import json
import os
import sqlite3
import subprocess
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

LABELS = {"results": [
    {"effective_time": "20260101",
     "openfda": {"brand_name": ["Tylenol"], "generic_name": ["ACETAMINOPHEN"],
                 "product_type": ["HUMAN OTC DRUG"]},
     "active_ingredient": ["Acetaminophen 500 mg"],
     "purpose": ["Pain reliever/fever reducer"],
     "indications_and_usage": ["temporarily relieves minor aches and pains due to headache"],
     "warnings": ["Liver warning"], "dosage_and_administration": ["2 caplets every 6 hours"]},
]}


def _manifest(partition_urls, padding_kb):
    """Shaped like api.fda.gov/download.json: every dataset in one document.
    The real one is ~600 KB, mostly the device/event partition list."""
    filler = [{"display_name": f"/device/event (part {i})", "size_mb": "100.00", "records": 1,
               "file": f"https://download.open.fda.gov/device/event/part-{i:06d}.json.zip"}
              for i in range(padding_kb * 1024 // 150)]
    return {"meta": {}, "results": {
        "device": {"event": {"partitions": filler}},
        "drug": {"label": {"export_date": "2026-12-04", "partitions": [
            {"display_name": f"/drug/label (part {n})", "file": url, "size_mb": "0.01", "records": 1}
            for n, url in enumerate(partition_urls, 1)]}},
    }}


def _run(tmp_path, manifest, prefix=None):
    storage = tmp_path / "storage"
    storage.mkdir(exist_ok=True)
    manifest_file = tmp_path / "download.json"
    manifest_file.write_text(json.dumps(manifest))
    env = dict(os.environ,
               SURVIVE_OPENFDA_MANIFEST_URL=manifest_file.as_uri(),
               SURVIVE_OPENFDA_PARTITION_PREFIX=prefix or (tmp_path.as_uri() + "/"),
               SURVIVE_SPACE_MARGIN_MB="0")
    proc = subprocess.run(
        ["bash", str(REPO / "download" / "drug_reference.sh"), "--storage", str(storage)],
        env=env, capture_output=True, text=True, timeout=120, check=False)
    return proc, storage, manifest_file


def _partition(tmp_path, name="drug-label-0001-of-0001.json.zip"):
    path = tmp_path / name
    with zipfile.ZipFile(path, "w") as z:
        z.writestr(name.removesuffix(".zip"), json.dumps(LABELS))
    return path.as_uri()


def test_a_full_size_manifest_downloads_and_builds_the_index(tmp_path):
    """Seen on a real Pi: 'No partitions found in the openFDA manifest'. The
    600 KB manifest was passed to python as ONE command-line argument; Linux
    caps a single argument at 128 KB, python never started, and its error was
    hidden. A manifest of realistic size must parse."""
    manifest = _manifest([_partition(tmp_path)], padding_kb=600)
    proc, storage, manifest_file = _run(tmp_path, manifest)
    assert manifest_file.stat().st_size > 400_000        # well past the 128 KB limit
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert "openFDA lists 1 partitions" in proc.stdout
    assert (storage / "drugs" / "raw" / "drug-label-0001-of-0001.json.zip").exists()
    conn = sqlite3.connect(storage / ".drug_index.db")
    rows = conn.execute(
        "SELECT d.brand_name FROM drug_uses t JOIN drugs d ON d.id = t.rowid "
        "WHERE drug_uses MATCH 'headache'").fetchall()
    assert rows == [("Tylenol",)]


def test_urls_outside_the_download_host_are_not_fetched(tmp_path):
    """Each URL is handed to curl, so only the expected host's zips qualify."""
    good = _partition(tmp_path)
    manifest = _manifest([good, "https://example.com/evil.zip", "file:///etc/passwd",
                          good.replace(".zip", ".sh")], padding_kb=1)
    proc, storage, _ = _run(tmp_path, manifest)
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert "openFDA lists 1 partitions" in proc.stdout
    assert [p.name for p in (storage / "drugs" / "raw").iterdir()] == ["drug-label-0001-of-0001.json.zip"]


def test_an_unreadable_manifest_says_why(tmp_path):
    proc, _, _ = _run(tmp_path, {"results": {"drug": {}}})
    assert proc.returncode == 1
    assert "No drug-label partitions found" in proc.stdout
    assert "KeyError" in proc.stdout                      # the real reason, not silence
