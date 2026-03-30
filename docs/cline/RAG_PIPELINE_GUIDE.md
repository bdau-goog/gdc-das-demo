# RAG Pipeline Guide — DAS Web UI Chat Engine

**Applicable component:** `das-web-ui` (`/api/chat` endpoint)  
**Last updated:** 2026-03-05

---

## 1. What RAG Is (and Isn't)

**RAG (Retrieval-Augmented Generation)** is not fine-tuning. The Gemini model is never retrained or modified. Instead, when a user asks a question, the system retrieves the most relevant passages from a pre-indexed document corpus and injects them directly into the Gemini prompt context window. Gemini then answers using both its training knowledge and the retrieved text.

The practical effect:
- **Without RAG:** Gemini answers from training data — reliable for general CCS/DAS principles, but may hallucinate specific field values (depths, pressures, magnitudes, dates).
- **With RAG:** The exact relevant passage from your source document is in the prompt. Gemini quotes real data rather than fabricating it.

This distinction matters on a live demo stage.

---

## 2. Architecture: Two-Plane Chat Engine

Every `/api/chat` request runs two data planes **in parallel** (`asyncio.gather`), then synthesizes both results into a single Gemini streaming call.

```
User question
     │
     ├──► Plane 1: Vertex AI RAG Engine ──► top-5 document chunks
     │                                      (static field literature)
     │
     └──► Plane 2: Text-to-SQL ──────────► Gemini generates SELECT
                                           → executed read-only against
                                             das_hot_store_v13 Postgres
                                           → returns live event rows
     │
     └──► Synthesis prompt assembled:
            [system persona]
            [live DB rows]          ← Plane 2
            [document passages]     ← Plane 1
            [user question]
            │
            └──► Gemini (gemini-2.0-flash-001)
                 streams response via SSE → browser chat drawer
```

Both planes degrade gracefully and independently. If either fails, the other still produces a useful answer.

---

## 3. Vertex AI RAG Engine — Internals

### 3.1 Ingestion (offline, one-time per document)

When you run `manage_rag_corpus.py --action ingest`, the following happens inside GCP:

1. Your PDF/TXT is uploaded to the Vertex AI RAG Engine API.
2. Vertex AI chunks the document into ~512-token passages.
3. Each chunk is passed through an embedding model (converts text → a dense vector of floats).
4. Vectors are stored in the corpus index at:  
   `projects/ceraweek-03363036-project-3/locations/us-central1/ragCorpora/<corpus_id>`

The original files are stored in the corpus. No local files are needed after ingestion. The `das-web-ui` pod never touches the PDFs directly.

### 3.2 Retrieval (live, per query)

At query time, `_run_rag_retrieval()` in `main.py` utilizes the `RAG_LOCATION` env variable to switch the Vertex context, then calls:

```python
rag.retrieval_query(
    rag_resources=[rag.RagResource(rag_corpus=RAG_CORPUS_NAME)],
    text=question,
    rag_retrieval_config=rag.RagRetrievalConfig(top_k=5),
)
```

Vertex AI embeds the user's question into the same vector space and performs a nearest-neighbor search across all stored chunks. The **top-5 most semantically similar passages** are returned as raw text and injected into the synthesis prompt.

### 3.3 The Corpus is Persistent

The Vertex AI corpus is a durable GCP resource — it survives pod restarts, image rebuilds, and cluster operations. Ingestion is **incremental**: adding a new document does not require recreating the corpus or re-ingesting existing files.

---

## 4. The Linkage: `RAG_CORPUS_NAME`

The **only** connection between the running pod and the Vertex AI corpus is the `RAG_CORPUS_NAME` environment variable in `das-web-ui/k8s/base/deployment.yaml`:

```yaml
- name: RAG_CORPUS_NAME
  value: ""    # ← empty = Plane 1 silently skipped
```

When populated, it holds the full GCP resource name:
```yaml
- name: RAG_CORPUS_NAME
  value: "projects/ceraweek-03363036-project-3/locations/us-central1/ragCorpora/1234567890"
```

`main.py` reads this at startup:
```python
RAG_CORPUS_NAME = os.getenv("RAG_CORPUS_NAME", "")
```

If empty, `_run_rag_retrieval()` returns `[]` immediately — no API call, no error, no impact on Plane 2 or the synthesis.

Changing the corpus only requires updating this env var and doing a rollout restart — **no image rebuild needed.**

---

## 5. Management Script Reference

All corpus operations are performed via `scripts/manage_rag_corpus.py`.

### Prerequisites
```bash
pip install google-cloud-aiplatform
# Auth: the script uses ADC (Application Default Credentials) or
# GOOGLE_APPLICATION_CREDENTIALS env var pointing to a SA key.
# On the GKE VM, gcloud auth application-default login is sufficient.
```

### Actions

#### Create a corpus (one-time)
```bash
python scripts/manage_rag_corpus.py --action create \
  --display-name "DAS CCS Knowledge Base"
```
Prints the corpus resource name. Copy it — you need it for all subsequent operations.

#### List all corpora in the project
```bash
python scripts/manage_rag_corpus.py --action list
```

#### Ingest a single document
```bash
python scripts/manage_rag_corpus.py --action ingest \
  --corpus "projects/ceraweek-03363036-project-3/locations/us-central1/ragCorpora/<ID>" \
  --file rag-documents/ibdp-field-report-2012.pdf
```

#### Ingest all documents in `rag-documents/` at once
```bash
python scripts/manage_rag_corpus.py --action ingest-all \
  --corpus "projects/ceraweek-03363036-project-3/locations/us-central1/ragCorpora/<ID>"
```
Supported file types: `.pdf`, `.txt`, `.md`, `.docx`

#### Delete a corpus (irreversible — prompts for confirmation)
```bash
python scripts/manage_rag_corpus.py --action delete \
  --corpus "projects/ceraweek-03363036-project-3/locations/us-central1/ragCorpora/<ID>"
```

---

## 6. Phase 4 Bootstrap — Step-by-Step

This section completes the RAG pipeline end-to-end for the first time.

### Step 1 — Create the corpus
```bash
python scripts/manage_rag_corpus.py --action create \
  --display-name "DAS CCS Knowledge Base"
# Note the returned resource name:
# → projects/ceraweek-03363036-project-3/locations/us-central1/ragCorpora/XXXXXXXXX
```

### Step 2 — Add seed documents
Drop PDFs into `rag-documents/`. Recommended documents for CERAWeek 2026:

| Filename | Description | Source |
|---|---|---|
| `ibdp-field-report-2012.pdf` | IBDP injection history, microseismic catalog, well data | NETL |
| `epa-class-vi-uic-guidance.pdf` | EPA Class VI UIC permit requirements for CO₂ sequestration | EPA |
| `das-carbon-storage-review.pdf` | DAS principles and case studies for CCS monitoring | Published |
| `packer-bypass-diagnostics.pdf` | Well integrity diagnostics — packer bypass, casing leak signatures | Industry |
| `microseismic-hazard-framework.pdf` | Induced seismicity traffic-light protocol for CCS | IEAGHG |

> **Document selection guidance:** Prioritize documents with specific numerical field data (injection volumes, microseismic magnitudes, depths). Gemini already handles general CCS concepts reliably from training data — RAG adds the most value for factual, field-specific answers that could otherwise be hallucinated.

### Step 3 — Commit the files (GitOps requirement)
```bash
git add rag-documents/
git commit -m "rag: add CERAWeek seed documents"
git push
```

### Step 4 — Ingest all documents
```bash
python scripts/manage_rag_corpus.py --action ingest-all \
  --corpus "projects/ceraweek-03363036-project-3/locations/us-central1/ragCorpora/XXXXXXXXX"
```

### Step 5 — Set `RAG_CORPUS_NAME` in deployment
Edit `das-web-ui/k8s/base/deployment.yaml`:
```yaml
- name: RAG_CORPUS_NAME
  value: "projects/ceraweek-03363036-project-3/locations/us-central1/ragCorpora/XXXXXXXXX"
```

### Step 6 — Redeploy (env var change only — no image rebuild)
```bash
kubectl rollout restart deployment/das-web-ui -n gdc-das-dev
# Verify:
kubectl rollout status deployment/das-web-ui -n gdc-das-dev
```

### Step 7 — Smoke test
Open the chat drawer at `das-cwd.bdau.io` and ask:
> *"What does IBDP field history say about microseismic clustering near injection wells?"*

A successful RAG response will cite specific IBDP data (depths, magnitudes, dates) rather than generic CCS principles.

---

## 7. Inspecting the Corpus in GCP Console

**URL:** `https://console.cloud.google.com/vertex-ai/rag?project=ceraweek-03363036-project-3`

1. Navigate to **Vertex AI → RAG Engine**
2. Click the corpus name to expand it
3. Each ingested file is listed with:
   - File display name
   - Ingestion status (`ACTIVE` / `FAILED`)
   - Number of chunks indexed
   - Ingestion timestamp

This is the authoritative view of what the RAG retriever can actually access.

---

## 8. Current Corpus Status

| Item | Value |
|---|---|
| **GCP Project** | `ceraweek-03363036-project-3` |
| **Location** | `us-west1` *(Google Cloud restricts new RAG corpora in us-central1)* |
| **Corpus resource name** | *(not yet created — run `--action create`)* |
| **Documents ingested** | 0 |
| **`RAG_CORPUS_NAME` in deployment** | `""` (empty — Plane 1 skipped; Plane 2 + Gemini base knowledge active) |

---

## 9. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `/health` shows `rag_corpus: "(not configured)"` | `RAG_CORPUS_NAME` env var is empty | Set corpus name in `deployment.yaml`, rollout restart |
| Plane 1 returns 0 chunks for all questions | Corpus exists but no documents ingested | Run `ingest-all` |
| `RAG retrieval failed (non-fatal)` in pod logs | SA key lacks `roles/aiplatform.user` | Grant the role to `das-assessor-sa@ceraweek-03363036-project-3.iam.gserviceaccount.com` |
| Chat answers look generic, no field-specific data | Plane 1 working but relevant doc not ingested | Add and ingest the specific document containing that data |
| `ingest` command fails with `PERMISSION_DENIED` | Script using wrong credentials | Ensure `GOOGLE_APPLICATION_CREDENTIALS` points to `das-assessor-key` or run `gcloud auth application-default login` |

---

*See also: `rag-documents/README.md` for document directory layout.*
