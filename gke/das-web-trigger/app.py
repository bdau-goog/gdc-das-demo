"""
das-web-trigger — Flask backend for the 2D Geographic MQTT trigger UI.

This service provides a Leaflet.js frontend allowing operators to right-click
on actual well coordinates to trigger simulated events via MQTT to the field.

Runs on GKE with a LoadBalancer to act as the primary demo stand command console.
"""

import json
import logging
import os
import sys
import time

import psycopg2
from typing import Optional, Tuple
from flask import Flask, jsonify, make_response, request, send_file
import paho.mqtt.client as mqtt

# ── Logging ──────────────────────────────────────────────────────────────────
logging.basicConfig(stream=sys.stdout, level=logging.INFO,
                    format='%(asctime)s %(levelname)s %(name)s: %(message)s')
logger = logging.getLogger("das-web-trigger")

app = Flask(__name__)

# ── MQTT Config ───────────────────────────────────────────────────────────────
MQTT_RELAY_HOST = os.environ.get('MQTT_RELAY_HOST', '<TF_MQTT_RELAY_IP>')
MQTT_RELAY_PORT = int(os.environ.get('MQTT_RELAY_PORT', '1883'))
MQTT_TOPIC      = os.environ.get('MQTT_TOPIC', 'demo/trigger')
MQTT_TOKEN      = os.environ.get('MQTT_TOKEN', '')   # from das-security-token secret

# ── Postgres Config ───────────────────────────────────────────────────────────
PG_HOST     = os.environ.get('POSTGRES_HOST', '127.0.0.1')   # cloud-sql-proxy sidecar
PG_USER     = os.environ.get('POSTGRES_USER', 'postgres')
PG_PASSWORD = os.environ.get('POSTGRES_PASSWORD', 'postgres')
PG_DB       = os.environ.get('POSTGRES_DB', 'das_hot_store_v13')

logger.info(f"Starting das-web-trigger | relay={MQTT_RELAY_HOST}:{MQTT_RELAY_PORT} | "
            f"token={'configured ✓' if MQTT_TOKEN else 'NOT SET ⚠'} | db={PG_DB}")

# ── Valid event types ─────────────────────────────────────────────────────────
VALID_EVENT_TYPES = {
    'microseismic_local',
    'microseismic_regional',
    'surface_casing_leak',
    'aquifer_breach',
    'packer_bypass',
    'resolve_event',
}
LEAK_TYPES = {'surface_casing_leak', 'aquifer_breach', 'packer_bypass'}

# ── Fallback well list when Postgres well_definitions is unavailable ───────────
FALLBACK_WELLS = [
    {'well_id': 'CCS1', 'well_type': 'injection', 'location': {'lat': 39.8769, 'lon': -88.8934}, 'zones': {'monitoring_depth_m': 2200}},
    {'well_id': 'VW1', 'well_type': 'monitoring', 'location': {'lat': 39.8800, 'lon': -88.8900}, 'zones': {'monitoring_depth_m': 2200}},
]

# ── Helpers ───────────────────────────────────────────────────────────────────

def get_db():
    return psycopg2.connect(host=PG_HOST, user=PG_USER, password=PG_PASSWORD, dbname=PG_DB)

def publish_mqtt(payload: dict) -> Tuple[bool, Optional[str]]:
    if MQTT_TOKEN:
        payload = {**payload, 'token': MQTT_TOKEN}
    try:
        client_id = f"das-web-trigger-{int(time.time())}"
        client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=client_id)
        client.connect(MQTT_RELAY_HOST, MQTT_RELAY_PORT, keepalive=10)
        client.loop_start()
        result = client.publish(MQTT_TOPIC, json.dumps(payload), qos=1)
        result.wait_for_publish(timeout=5.0)
        client.loop_stop()
        client.disconnect()
        logger.info(f"✅ Published: {payload.get('anomaly_type')} → {payload.get('well_id')}")
        return True, None
    except Exception as exc:
        logger.error(f"❌ MQTT publish failed: {exc}")
        return False, str(exc)

# ── Routes ────────────────────────────────────────────────────────────────────

@app.route('/')
def index():
    resp = make_response(send_file('index.html'))
    resp.headers['Cache-Control'] = 'no-cache, no-store, must-revalidate'
    resp.headers['Pragma'] = 'no-cache'
    resp.headers['Expires'] = '0'
    return resp

@app.route('/api/mqtt_status')
def mqtt_status():
    return jsonify({
        'relay_host': MQTT_RELAY_HOST,
        'relay_port': MQTT_RELAY_PORT,
        'topic': MQTT_TOPIC,
        'token_configured': bool(MQTT_TOKEN),
    })

@app.route('/api/wells')
def get_wells():
    conn = None
    try:
        conn = get_db()
        cur = conn.cursor()
        cur.execute("""
            SELECT well_id, well_type, location, zones
            FROM well_definitions
        """)
        rows = cur.fetchall()
        cur.close()
        
        wells = []
        for r in rows:
            loc = r[2] if isinstance(r[2], dict) else (json.loads(r[2]) if r[2] else {})
            zones = r[3] if isinstance(r[3], dict) else (json.loads(r[3]) if r[3] else {})
            wells.append({
                'well_id': r[0],
                'well_type': r[1],
                'location': loc,
                'zones': zones
            })
            
        logger.info(f"Loaded {len(wells)} wells from well_definitions")
        return jsonify({'wells': wells, 'source': 'postgres'})
    except Exception as exc:
        logger.warning(f"well_definitions unavailable ({exc}), using fallback")
        return jsonify({'wells': FALLBACK_WELLS, 'source': 'fallback'})
    finally:
        if conn:
            conn.close()

@app.route('/api/trigger', methods=['POST'])
def trigger_event():
    req = request.json or {}
    anomaly_type = req.get('anomaly_type', '').strip()
    well_id      = req.get('well_id', 'CCS1')
    if well_id:
        well_id = str(well_id).strip()
        
    intensity    = float(req.get('intensity', 1.5))
    duration_m   = int(req.get('duration_m', 60))

    if anomaly_type not in VALID_EVENT_TYPES:
        return jsonify({'status': 'error', 'message': f"Unknown event type: '{anomaly_type}'"}), 400

    if anomaly_type == 'microseismic_regional':
        well_id = 'FIELD'
    elif anomaly_type == 'microseismic_local' and well_id == 'FIELD':
        return jsonify({'status': 'error', 'message': 'microseismic_local requires a specific well_id, not FIELD'}), 400

    if anomaly_type in LEAK_TYPES and not (well_id.upper().startswith('INJ') or well_id.upper().startswith('CCS')):
        return jsonify({'status': 'error', 'message': f'{anomaly_type} requires an injection well. Monitoring wells are passive instruments.'}), 400

    # For resolve_event, we just send a duration of 0 to stop any active leak on that well
    if anomaly_type == 'resolve_event':
        duration_m = 0

    payload = {
        'well_id':      well_id,
        'anomaly_type': anomaly_type,
        'intensity':    intensity,
        'duration_m':   duration_m,
    }

    success, error = publish_mqtt(payload)

    if success:
        return jsonify({'status': 'success', 'message': f'Trigger dispatched via MQTT relay', 'payload': payload})
    return jsonify({'status': 'error', 'message': f'MQTT relay unreachable: {error}'}), 500

@app.route('/api/active_events')
def get_active_events():
    """Return active hot_events from Postgres to color wells orange."""
    conn = None
    try:
        conn = get_db()
        cur = conn.cursor()
        cur.execute("""
            SELECT event_id, status, source_well_id
            FROM hot_events
            WHERE status IN ('ACTIVE', 'RESOLVING')
        """)
        rows = cur.fetchall()
        cur.close()
        return jsonify([{
            'event_id':      r[0],
            'status':        r[1],
            'source_well_id': r[2]
        } for r in rows])
    except Exception as exc:
        logger.error(f"Active events query failed: {exc}")
        return jsonify({'error': str(exc)}), 500
    finally:
        if conn:
            conn.close()

@app.route('/api/dismiss_well_event', methods=['POST'])
def dismiss_well_event():
    """Mark all active events for a specific well as DISMISSED."""
    req = request.json or {}
    well_id = req.get('well_id')
    if not well_id:
        return jsonify({'error': 'Missing well_id'}), 400

    conn = None
    try:
        conn = get_db()
        cur = conn.cursor()
        cur.execute("""
            UPDATE hot_events
            SET status = 'DISMISSED', updated_at = NOW()
            WHERE source_well_id = %s
              AND status IN ('ACTIVE', 'RESOLVING')
        """, (well_id,))
        conn.commit()
        affected = cur.rowcount
        cur.close()
        
        # If we didn't dismiss a physical well, maybe it was a FIELD event
        if affected == 0 and well_id == 'FIELD':
             cur = conn.cursor()
             cur.execute("""
                UPDATE hot_events
                SET status = 'DISMISSED', updated_at = NOW()
                WHERE source_well_id = 'FIELD'
                  AND status IN ('ACTIVE', 'RESOLVING')
             """)
             conn.commit()
             affected = cur.rowcount
             cur.close()

        if affected > 0:
            logger.info(f"Dismissed {affected} events for well {well_id}")
            return jsonify({'status': 'success', 'well_id': well_id, 'dismissed_count': affected})
        return jsonify({'error': 'No active events found for well'}), 404
    except Exception as exc:
        logger.error(f"Dismiss failed: {exc}")
        if conn:
            conn.rollback()
        return jsonify({'error': str(exc)}), 500
    finally:
        if conn:
            conn.close()

@app.route('/health')
def health():
    return jsonify({'status': 'ok', 'service': 'das-web-trigger'}), 200

if __name__ == '__main__':
    app.run(host='0.0.0.0', port=8080, debug=False)
