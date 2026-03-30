#!/bin/bash
# scripts/setup-bigquery.sh
# Sets up the BigQuery WORM vault for cold-path strain data snapshots

set -e

PROJECT_ID="ceraweek-03363036-project-3"
DATASET_ID="das_cold_store"
TABLE_ID="raw_strain_data"

echo "====================================================="
echo "🗄️ Setting up BigQuery Cold Store in project: $PROJECT_ID"
echo "====================================================="

# 1. Create Dataset if it doesn't exist
echo "Checking dataset: $DATASET_ID..."
if bq show "$PROJECT_ID:$DATASET_ID" >/dev/null 2>&1; then
    echo "✅ Dataset $DATASET_ID already exists."
else
    echo "Creating dataset $DATASET_ID..."
    bq --project_id=$PROJECT_ID mk \
       --description "DAS Cold Storage WORM Vault for ML Training" \
       --dataset $DATASET_ID
    echo "✅ Dataset created."
fi

# 2. Create Table if it doesn't exist
echo "Checking table: $TABLE_ID..."
if bq show "$PROJECT_ID:$DATASET_ID.$TABLE_ID" >/dev/null 2>&1; then
    echo "✅ Table $TABLE_ID already exists."
    # We could theoretically run a schema update here if needed
else
    echo "Creating table $TABLE_ID..."
    bq mk \
      --table \
      --description "Raw acoustic strain snapshots (baseline and events) from GDC Edge" \
      --time_partitioning_field timestamp \
      --time_partitioning_type DAY \
      --schema "timestamp:TIMESTAMP,snapshot_type:STRING,event_id:STRING,well_id:STRING,duration_ms:INTEGER,sample_rate_hz:INTEGER,channel_count:INTEGER,strain_data:JSON" \
      $PROJECT_ID:$DATASET_ID.$TABLE_ID
    echo "✅ Table created."
fi

echo "====================================================="
echo "🎉 BigQuery Cold Store Setup Complete!"
echo "Note: This is an append-only WORM vault. Clear-events scripts MUST NOT truncate this table."
echo "====================================================="
