"""Extract and normalize all synthetic data from Hackathon .docx files into JSON."""
from __future__ import annotations

import json
import pathlib
import re
import xml.etree.ElementTree as ET
import zipfile
from typing import Any

W_NS = "{http://schemas.openxmlformats.org/wordprocessingml/2006/main}"

DEFAULT_HACKATHON_DIR = pathlib.Path("/Users/zubetsint/Downloads/Хакатон")
BACKEND_SEED_PATH = pathlib.Path(__file__).resolve().parent / "data" / "seed_data.json"
IOS_SEED_PATH = pathlib.Path(__file__).resolve().parent.parent / "iOS" / "ChaCha" / "SeedData.json"


def read_docx_paragraphs(path: pathlib.Path) -> list[str]:
    with zipfile.ZipFile(path) as zf:
        root = ET.fromstring(zf.read("word/document.xml"))
    lines: list[str] = []
    for elem in root.iter(W_NS + "p"):
        txt = "".join(t.text or "" for t in elem.iter(W_NS + "t")).strip()
        if txt:
            lines.append(txt)
    return lines


def read_docx_tables(path: pathlib.Path) -> list[list[str]]:
    with zipfile.ZipFile(path) as zf:
        root = ET.fromstring(zf.read("word/document.xml"))
    rows: list[list[str]] = []
    body = root.find(W_NS + "body")
    if body is None:
        return rows
    for tbl in body.findall(W_NS + "tbl"):
        for tr in tbl.findall(W_NS + "tr"):
            cells = [
                " ".join(
                    "".join(t.text or "" for t in p.iter(W_NS + "t")).strip()
                    for p in tc.findall(W_NS + "p")
                ).strip()
                for tc in tr.findall(W_NS + "tc")
            ]
            if any(cells):
                rows.append(cells)
    return rows


def extract_json_block(path: pathlib.Path) -> dict[str, Any]:
    raw = "\n".join(read_docx_paragraphs(path))
    start = raw.find("{")
    if start == -1:
        raise ValueError(f"No JSON object found in {path}")
    cleaned = re.sub(r"\bNULL\b", "null", raw[start:])
    return json.loads(cleaned)


def build_seed(src_dir: pathlib.Path) -> dict[str, Any]:
    # 1. Clients
    clients_payload = extract_json_block(src_dir / "Клиенты" / "Клиенты список.docx")
    clients: list[dict[str, Any]] = clients_payload["clients"]
    clients_by_id = {int(c["id"]): c for c in clients}

    # 2. Balances (normalize raw IBAN -> canonical client.accounts[idx])
    balance_rows = read_docx_tables(src_dir / "Баланс" / "Балансы счетов.docx")
    raw_balances_by_client: dict[int, list[tuple[str, str]]] = {}
    for row in balance_rows:
        if len(row) < 3 or not row[0].isdigit():
            continue
        cid = int(row[0])
        raw_iban = row[1].strip()
        bal_dec = f"{float(row[2].strip()):.2f}"
        raw_balances_by_client.setdefault(cid, []).append((raw_iban, bal_dec))

    accounts: list[dict[str, Any]] = []
    raw_to_canonical_iban_per_client: dict[tuple[int, str], str] = {}

    for cid, client in clients_by_id.items():
        canonical_ibans: list[str] = client.get("accounts", [])
        raw_list = raw_balances_by_client.get(cid, [])
        for idx, canon_iban in enumerate(canonical_ibans):
            if idx < len(raw_list):
                raw_iban, bal_str = raw_list[idx]
                raw_to_canonical_iban_per_client[(cid, raw_iban)] = canon_iban
            else:
                bal_str = "0.00"
            accounts.append(
                {
                    "accountNumber": canon_iban,
                    "clientId": cid,
                    "name": "Основной счёт" if idx == 0 else f"Расчётный счёт №{idx + 1}",
                    "currency": {"code": "933", "alphaCode": "BYN"},
                    "balance": bal_str,
                }
            )

    # 3. Documents (load all client document files and normalize customer account IBANs)
    documents_by_client: dict[str, list[dict[str, Any]]] = {str(cid): [] for cid in clients_by_id}
    recovered_counterparties_by_unp: dict[str, dict[str, str]] = {}

    docs_dir = src_dir / "Документы"
    for doc_file in sorted(docs_dir.glob("Документы клиента *.docx")):
        m = re.search(r"(\d{8,})", doc_file.name)
        if not m:
            continue
        cid = int(m.group(1))
        doc_payload = extract_json_block(doc_file)
        canon_accounts = clients_by_id[cid].get("accounts", [])
        normalized_docs: list[dict[str, Any]] = []

        for doc in doc_payload.get("documents", []):
            attrs = doc.get("attributes", [])
            attr_map: dict[str, str] = {}
            for item in attrs:
                if item.get("enumName") == "COMMON_COLUMNS_CUSTOMER_ACCOUNT":
                    raw_acc = item.get("value") or ""
                    if raw_acc not in canon_accounts:
                        mapped = raw_to_canonical_iban_per_client.get((cid, raw_acc))
                        if mapped:
                            item["value"] = mapped
                        elif canon_accounts:
                            item["value"] = canon_accounts[0]
                if item.get("enumName") and item.get("value") is not None:
                    attr_map[item["enumName"]] = str(item["value"])

            cp_unp = attr_map.get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER")
            cp_name = attr_map.get("COMMON_COLUMNS_CONTRAGENT")
            if cp_unp and cp_name and cp_unp not in recovered_counterparties_by_unp:
                recovered_counterparties_by_unp[cp_unp] = {
                    "name": cp_name,
                    "unp": cp_unp,
                    "account": attr_map.get("COMMON_COLUMNS_CONTRAGENT_ACCOUNT", ""),
                    "bank": attr_map.get("CONTRAGENT_BANK_NAME", "ОАО 'СБЕР БАНК' Г.МИНСК"),
                    "bic": attr_map.get("COMMON_COLUMNS_CONTRAGENT_BANK_BIC", "BPSBBY2X"),
                }

            normalized_docs.append(doc)

        documents_by_client[str(cid)] = normalized_docs

    # 4. Counterparties (preserve multi-account CP-007/CP-010 AND recover missing CP-008/CP-011)
    cp_docx = src_dir / "Контрагенты" / "Контрагенты список.docx"
    cp_rows = read_docx_tables(cp_docx)
    cp_payload = extract_json_block(cp_docx)

    client_cp_links: dict[int, list[str]] = {cid: [] for cid in clients_by_id}
    for row in cp_rows:
        if len(row) >= 2 and row[0].isdigit():
            cid = int(row[0])
            cp_id = row[1].strip()
            if cp_id not in client_cp_links.setdefault(cid, []):
                client_cp_links[cid].append(cp_id)

    cp_entries_by_id: dict[str, list[dict[str, str]]] = {}
    for entry in cp_payload.get("counterparties", []):
        cp_entries_by_id.setdefault(entry["counterparty_id"], []).append(entry)

    # Recover CP-008 (UNP 200000108) and CP-011 (UNP 200000111) if missing in docx JSON
    expected_unp_for_cp = {f"CP-{i:03d}": f"{200000100 + i}" for i in range(1, 16)}
    for cp_id, expected_unp in expected_unp_for_cp.items():
        if cp_id not in cp_entries_by_id and expected_unp in recovered_counterparties_by_unp:
            rec = recovered_counterparties_by_unp[expected_unp]
            cp_entries_by_id[cp_id] = [{"counterparty_id": cp_id, **rec}]

    counterparties_by_client: dict[str, list[dict[str, str]]] = {str(cid): [] for cid in clients_by_id}
    for cid, cp_ids in client_cp_links.items():
        items: list[dict[str, str]] = []
        for cp_id in cp_ids:
            items.extend(cp_entries_by_id.get(cp_id, []))
        counterparties_by_client[str(cid)] = items

    return {
        "version": "1.0.0",
        "clients": clients,
        "accounts": accounts,
        "counterpartiesByClient": counterparties_by_client,
        "documentsByClient": documents_by_client,
    }


def main() -> None:
    seed = build_seed(DEFAULT_HACKATHON_DIR)
    BACKEND_SEED_PATH.parent.mkdir(parents=True, exist_ok=True)
    serialized = json.dumps(seed, ensure_ascii=False, indent=2)
    BACKEND_SEED_PATH.write_text(serialized, encoding="utf-8")
    if IOS_SEED_PATH.parent.exists():
        IOS_SEED_PATH.write_text(serialized, encoding="utf-8")
    total_docs = sum(len(v) for v in seed["documentsByClient"].values())
    total_cps = sum(len(v) for v in seed["counterpartiesByClient"].values())
    print(
        f"Seed generated: {len(seed['clients'])} clients, "
        f"{len(seed['accounts'])} accounts, "
        f"{total_cps} client-counterparty entries, "
        f"{total_docs} documents."
    )


if __name__ == "__main__":
    main()
