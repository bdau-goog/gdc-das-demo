# RAG Document Corpus — DAS Web UI Chat Engine

This directory holds source documents for the **Vertex AI RAG Engine** corpus used by
`/api/chat` (Plane 1 of the two-plane chat architecture).

---

## Architecture

The `/api/chat` endpoint operates on two knowledge planes:

| Plane | Source | Contents |
|---|---|---|
| **Plane 1** — RAG Engine | This directory → Vertex AI corpus | Static field literature, regulatory guidance, published research |
| **Plane 2** — Text-to-SQL | Live Postgres `das_hot_store_v13` | Real-time event data, detections, metrics |

At query time, Plane 1 retrieves the top-5 most relevant document chunks from the corpus.
These are concatenated with the live Postgres results and fed to Gemini for synthesis.

---

## How to Add Documents

1. Drop a PDF (or `.txt`) into this directory.
2. Run the management script:

```bash
python scripts/manage_rag_corpus.py --action ingest --file rag-documents/<filename>
```

Or to ingest the entire directory at once:

```bash
python scripts/manage_rag_corpus.py --action ingest-all
```

3. Commit the file to the repo so it travels with the GitOps pipeline:

```bash
git add rag-documents/<filename>
git commit -m "rag: add <document description>"
git push
```

> **Note:** The Vertex AI corpus is provisioned once and persists in GCP.
> Ingestion updates it incrementally — you do not need to recreate it.

---

## Recommended Seed Documents

These documents are high-priority for CERAWeek 2026 demo questions:

| File | Description | Source |
|---|---|---|
| `ibdp-field-report-2012.pdf` | Illinois Basin Decatur Project — Injection history, microseismic observations, field notes | NETL |
| `epa-class-vi-uic-guidance.pdf` | EPA Class VI Underground Injection Control — permit requirements for CO₂ sequestration | EPA |
| `das-carbon-storage-review.pdf` | Distributed Acoustic Sensing for carbon storage monitoring — principles and case studies | Published |
| `packer-bypass-diagnostics.pdf` | Well integrity diagnostics — packer bypass identification, surface casing leak signatures | Industry |
| `microseismic-hazard-framework.pdf` | Induced seismicity traffic-light protocol for CCS operations | IEAGHG |

---

## Corpus Bootstrap

To create the corpus for the first time (one-time operation per GCP project):

```bash
python scripts/manage_rag_corpus.py --action create --display-name "DAS CCS Knowledge Base"
```

Save the returned corpus resource name and set it as `RAG_CORPUS_NAME` in
`das-web-ui/k8s/base/deployment.yaml`, then redeploy:

```bash
cd das-web-ui && DEPLOY_VERSION=v1.3 ./start-das-web-ui.sh
```

---

## Current Corpus Status

| Item | Value |
|---|---|
| **GCP Project** | `ceraweek-03363036-project-3` |
| **Location** | `us-central1` |
| **Corpus resource name** | *(not yet created — run manage_rag_corpus.py --action create)* |
| **Documents ingested** | 0 |
| **`RAG_CORPUS_NAME` in deployment** | `""` (empty = Plane 1 skipped; Plane 2 + Gemini knowledge still active) |

---

*Last updated: 2026-03-05*
