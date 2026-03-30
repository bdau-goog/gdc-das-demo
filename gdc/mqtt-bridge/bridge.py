import paho.mqtt.client as mqtt
import json
import os
import time
import logging
import sys
import traceback

# Configuration
CLOUD_BROKER   = os.getenv("CLOUD_BROKER_HOST", "mqtt.bdau.io")
CLOUD_PORT     = int(os.getenv("CLOUD_BROKER_PORT", 443))       # WSS port
CLOUD_USE_SSL  = os.getenv("CLOUD_USE_SSL", "false").lower() == "true"
CLOUD_CA_CERT  = os.getenv("CLOUD_CA_CERT", "")                # Path to CA cert for self-signed TLS
CLOUD_USER     = os.getenv("RELAY_USER", "relay-user")
CLOUD_PASS     = os.getenv("RELAY_PASS", "secure-password")
CLOUD_TOPIC    = os.getenv("CLOUD_TOPIC", "demo/trigger")

LOCAL_BROKER = os.getenv("LOCAL_BROKER_HOST", "rabbitmq.gdc-das-dev.svc.cluster.local")
LOCAL_PORT = int(os.getenv("LOCAL_BROKER_PORT", 1883))
LOCAL_USER = os.getenv("LOCAL_USER", "das-processor")
LOCAL_PASS = os.getenv("LOCAL_PASS", "secure-password")
LOCAL_TOPIC = os.getenv("LOCAL_TOPIC", "demo/trigger")

# Security token — must be present in payload or message is dropped
EXPECTED_TOKEN = os.getenv("EXPECTED_TOKEN", "")

logging.basicConfig(level=logging.INFO, format='%(asctime)s - %(name)s - %(levelname)s - %(message)s')
logger = logging.getLogger("bridge-agent")

def on_cloud_connect(client, userdata, flags, reason_code, properties):
    rc = reason_code
    if rc == 0:
        logger.info("☁️ Connected to Cloud Broker")
        client.subscribe(CLOUD_TOPIC)
        logger.info(f"📡 Subscribed to {CLOUD_TOPIC}")
    else:
        logger.error(f"❌ Cloud Connection Failed: {rc}")

def on_cloud_message(client, userdata, msg):
    logger.info(f"📩 Received from Cloud: {msg.topic}")
    try:
        payload_str = msg.payload.decode('utf-8')
        payload = json.loads(payload_str)

        # ── Security Token Validation ───────────────────────────────────────
        # If EXPECTED_TOKEN is configured, the payload MUST contain a matching
        # 'token' field. Messages without it are silently dropped here on GDC —
        # they never reach mqtt-gateway or the simulator.
        if EXPECTED_TOKEN:
            incoming_token = payload.get('token')
            if incoming_token != EXPECTED_TOKEN:
                logger.warning(f"🚫 Dropped message: invalid or missing security token")
                return
            # Strip the token before forwarding — gateway.py does not need it
            payload.pop('token', None)
            payload_str = json.dumps(payload)
            logger.info(f"✅ Token validated and stripped")
        # ── End Token Validation ────────────────────────────────────────────

        # Forward sanitized payload to local GDC broker
        local_client.publish(LOCAL_TOPIC, payload_str)
        logger.info(f"🚀 Forwarded to Local: {LOCAL_TOPIC}")

    except json.JSONDecodeError:
        logger.warning(f"⚠️ Non-JSON payload received — dropping (cannot validate token)")
    except Exception as e:
        logger.error(f"❌ Forwarding Failed: {e}")

def on_local_connect(client, userdata, flags, reason_code, properties):
    rc = reason_code
    if rc == 0:
        logger.info("🏠 Connected to Local Broker")
    else:
        logger.error(f"❌ Local Connection Failed: {rc}")

# Setup Local Client (VERSION2)
local_client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2)
local_client.username_pw_set(LOCAL_USER, LOCAL_PASS)
local_client.on_connect = on_local_connect

# Setup Cloud Client (VERSION2)
cloud_client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, transport="websockets")
cloud_client.username_pw_set(CLOUD_USER, CLOUD_PASS)

# SSL/TLS Configuration
# For WSS with Terraform-generated self-signed certs, CLOUD_CA_CERT must point
# to the CA cert mounted from the mqtt-relay-ca K8s secret (/etc/ssl/mqtt/ca.crt).
if CLOUD_USE_SSL:
    if CLOUD_CA_CERT and os.path.isfile(CLOUD_CA_CERT):
        cloud_client.tls_set(ca_certs=CLOUD_CA_CERT)
        logger.info(f"🔐 TLS enabled — CA cert: {CLOUD_CA_CERT}")
    else:
        cloud_client.tls_set()
        logger.warning(f"⚠️ TLS enabled but CLOUD_CA_CERT not found at '{CLOUD_CA_CERT}' — self-signed cert will fail verification")
else:
    logger.warning("⚠️ SSL/TLS Disabled (Plain WebSockets) — set CLOUD_USE_SSL=true for production")

cloud_client.on_connect = on_cloud_connect
cloud_client.on_message = on_cloud_message

def main():
    logger.info("🌉 Starting MQTT Bridge Agent...")
    logger.info(f"   Local broker:  {LOCAL_BROKER}:{LOCAL_PORT}")
    logger.info(f"   Cloud broker:  {CLOUD_BROKER}:{CLOUD_PORT}  (WSS, TLS={CLOUD_USE_SSL}, CA='{CLOUD_CA_CERT}')")
    if EXPECTED_TOKEN:
        logger.info(f"🔐 Token validation ENABLED (token configured)")
    else:
        logger.warning("⚠️ Token validation DISABLED (EXPECTED_TOKEN not set)")

    retry_count = 0
    while True:
        try:
            logger.info(f"🔌 [attempt {retry_count + 1}] Connecting to local broker {LOCAL_BROKER}:{LOCAL_PORT}...")
            local_client.connect(LOCAL_BROKER, LOCAL_PORT, 60)
            local_client.loop_start()

            logger.info(f"🔌 [attempt {retry_count + 1}] Connecting to cloud broker {CLOUD_BROKER}:{CLOUD_PORT}...")
            cloud_client.connect(CLOUD_BROKER, CLOUD_PORT, 60)

            logger.info("✅ Both brokers connected — entering forwarding loop.")
            cloud_client.loop_forever()
            break  # clean exit from loop_forever (shouldn't happen in normal operation)

        except KeyboardInterrupt:
            logger.info("🛑 Stopping Bridge...")
            local_client.loop_stop()
            cloud_client.disconnect()
            local_client.disconnect()
            break

        except Exception as e:
            retry_count += 1
            logger.error(f"❌ [attempt {retry_count}] Connection failed: {type(e).__name__}: {e}")
            logger.error(f"   Full traceback:\n{traceback.format_exc()}")
            logger.warning(f"⏳ Retrying in 10s (attempt #{retry_count + 1} will follow)...")
            try:
                local_client.loop_stop()
            except Exception:
                pass
            time.sleep(10)

if __name__ == "__main__":
    main()
