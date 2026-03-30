#!/usr/bin/env python3
"""
manage_rag_corpus.py — Vertex AI RAG Engine corpus management for DAS Web UI.

Usage:
  python scripts/manage_rag_corpus.py --action create   [--display-name "DAS CCS Knowledge Base"]
  python scripts/manage_rag_corpus.py --action list
  python scripts/manage_rag_corpus.py --action ingest   --corpus <resource_name> --file rag-documents/<file>
  python scripts/manage_rag_corpus.py --action ingest-all --corpus <resource_name>
  python scripts/manage_rag_corpus.py --action delete   --corpus <resource_name>

After creating a corpus, copy the resource name into:
  das-web-ui/k8s/base/deployment.yaml → env.RAG_CORPUS_NAME
Then redeploy:
  cd das-web-ui && DEPLOY_VERSION=v1.3 ./start-das-web-ui.sh

Prerequisites:
  pip install google-cloud-aiplatform
  gcloud auth application-default login   (or set GOOGLE_APPLICATION_CREDENTIALS)
"""

import argparse
import os
import sys
import time

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

PROJECT    = os.getenv("GCP_PROJECT",  "ceraweek-03363036-project-3")
LOCATION   = os.getenv("GCP_LOCATION", "us-west1")
REPO_ROOT  = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DOCS_DIR   = REPO_ROOT # Because the script is in rag-documents/scripts, its parent's parent is the root? Wait, no.

SUPPORTED_EXTENSIONS = {".pdf", ".txt", ".md", ".docx"}


# ---------------------------------------------------------------------------
# Vertex AI init
# ---------------------------------------------------------------------------

def _init_vertexai():
    try:
        import vertexai
        vertexai.init(project=PROJECT, location=LOCATION)
        print(f"[init] Vertex AI: project={PROJECT} location={LOCATION}")
    except ImportError:
        print("ERROR: google-cloud-aiplatform not installed.")
        print("       Run: pip install google-cloud-aiplatform")
        sys.exit(1)


# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

def action_create(display_name: str):
    """Create a new RAG corpus and print its resource name."""
    from vertexai.preview import rag

    corpus = rag.create_corpus(display_name=display_name)
    print(f"\n[create] Corpus created:")
    print(f"  Display name  : {corpus.display_name}")
    print(f"  Resource name : {corpus.name}")
    print()
    print("Next steps:")
    print(f"  1. Set RAG_CORPUS_NAME={corpus.name!r} in das-web-ui/k8s/base/deployment.yaml")
    print(f"  2. Run: python scripts/manage_rag_corpus.py --action ingest-all --corpus {corpus.name!r}")
    print(f"  3. Redeploy: cd das-web-ui && DEPLOY_VERSION=v1.3 ./start-das-web-ui.sh")
    return corpus.name


def action_list():
    """List all RAG corpora in the project."""
    from vertexai.preview import rag

    corpora = list(rag.list_corpora())
    if not corpora:
        print("[list] No RAG corpora found in project.")
        return
    print(f"[list] {len(corpora)} corpus/corpora found:")
    for c in corpora:
        print(f"  {c.name}")
        print(f"    display_name: {c.display_name}")
        print(f"    create_time:  {getattr(c, 'create_time', 'n/a')}")
        print()


def action_ingest(corpus_name: str, filepath: str):
    """Ingest a single document into the corpus."""
    from vertexai.preview import rag

    if not os.path.isfile(filepath):
        print(f"ERROR: File not found: {filepath}")
        sys.exit(1)

    ext = os.path.splitext(filepath)[1].lower()
    if ext not in SUPPORTED_EXTENSIONS:
        print(f"ERROR: Unsupported file extension {ext!r}. Supported: {SUPPORTED_EXTENSIONS}")
        sys.exit(1)

    display_name = os.path.basename(filepath)
    print(f"[ingest] Uploading {filepath!r} → corpus {corpus_name!r} ...")

    # Upload local file to the corpus
    rag_file = rag.upload_file(
        corpus_name=corpus_name,
        path=filepath,
        display_name=display_name,
        description=f"Uploaded by manage_rag_corpus.py on {time.strftime('%Y-%m-%d')}",
    )
    print(f"[ingest] OK — file resource: {rag_file.name}")
    return rag_file.name


def action_ingest_all(corpus_name: str):
    """Ingest all supported documents in rag-documents/ into the corpus."""
    if not os.path.isdir(DOCS_DIR):
        print(f"ERROR: rag-documents/ directory not found at {DOCS_DIR}")
        sys.exit(1)

    files = [
        os.path.join(DOCS_DIR, f)
        for f in sorted(os.listdir(DOCS_DIR))
        if os.path.splitext(f)[1].lower() in SUPPORTED_EXTENSIONS
    ]

    if not files:
        print(f"[ingest-all] No supported documents found in {DOCS_DIR}/")
        print(f"             Supported extensions: {SUPPORTED_EXTENSIONS}")
        return

    print(f"[ingest-all] Found {len(files)} document(s) to ingest:")
    for f in files:
        print(f"  {f}")
    print()

    succeeded = 0
    for filepath in files:
        try:
            action_ingest(corpus_name, filepath)
            succeeded += 1
        except Exception as e:
            print(f"  WARNING: Failed to ingest {filepath}: {e}")

    print(f"\n[ingest-all] Done: {succeeded}/{len(files)} documents ingested.")


def action_delete(corpus_name: str):
    """Delete a RAG corpus (irreversible)."""
    from vertexai.preview import rag

    confirm = input(f"Delete corpus {corpus_name!r}? This is irreversible. [yes/no]: ")
    if confirm.strip().lower() != "yes":
        print("Aborted.")
        return
    rag.delete_corpus(name=corpus_name)
    print(f"[delete] Corpus deleted: {corpus_name}")


# ---------------------------------------------------------------------------
# CLI entrypoint
# ---------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(
        description="Vertex AI RAG Engine corpus management for DAS Web UI.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__,
    )
    parser.add_argument(
        "--action",
        required=True,
        choices=["create", "list", "ingest", "ingest-all", "delete"],
        help="Action to perform.",
    )
    parser.add_argument(
        "--corpus",
        default=os.getenv("RAG_CORPUS_NAME", ""),
        help="RAG corpus resource name (or set RAG_CORPUS_NAME env var).",
    )
    parser.add_argument(
        "--file",
        default="",
        help="Path to a single document to ingest (for --action ingest).",
    )
    parser.add_argument(
        "--display-name",
        default="DAS CCS Knowledge Base",
        help="Display name for --action create (default: 'DAS CCS Knowledge Base').",
    )
    # Allow CLI overrides of project/location
    global PROJECT, LOCATION
    parser.add_argument(
        "--project",
        default=PROJECT,
        help=f"GCP project ID (default: {PROJECT}).",
    )
    parser.add_argument(
        "--location",
        default=LOCATION,
        help=f"GCP location (default: {LOCATION}).",
    )
    args = parser.parse_args()

    PROJECT  = args.project
    LOCATION = args.location

    _init_vertexai()

    if args.action == "create":
        action_create(args.display_name)

    elif args.action == "list":
        action_list()

    elif args.action == "ingest":
        if not args.corpus:
            print("ERROR: --corpus is required for --action ingest")
            sys.exit(1)
        if not args.file:
            print("ERROR: --file is required for --action ingest")
            sys.exit(1)
        action_ingest(args.corpus, args.file)

    elif args.action == "ingest-all":
        if not args.corpus:
            print("ERROR: --corpus is required for --action ingest-all")
            sys.exit(1)
        action_ingest_all(args.corpus)

    elif args.action == "delete":
        if not args.corpus:
            print("ERROR: --corpus is required for --action delete")
            sys.exit(1)
        action_delete(args.corpus)


if __name__ == "__main__":
    main()
