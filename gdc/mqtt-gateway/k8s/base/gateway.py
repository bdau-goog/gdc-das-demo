#!/usr/bin/env python3
"""
MQTT-to-HTTP Gateway for DAS Simulator
Listens to MQTT trigger messages and forwards them to go-simulator HTTP API
"""

import os
import json
import logging
import time
import requests
import paho.mqtt.client as mqtt

# Configuration
MQTT_BROKER = os.environ.get('MQTT_BROKER', 'localhost')
MQTT_PORT = int(os.environ.get('MQTT_PORT', '1883'))
MQTT_TOPIC = os.environ.get('MQTT_TOPIC', 'demo/trigger')
SIMULATOR_URL = os.environ.get('SIMULATOR_URL', 'http://go-simulator:5000/trigger')

# Setup logging
logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s - %(name)s - %(levelname)s - %(message)s'
)
logger = logging.getLogger(__name__)

def on_connect(client, userdata, flags, reason_code, properties):
    """Callback when connected to MQTT broker"""
    rc = reason_code
    if rc == 0:
        logger.info(f"✅ Connected to MQTT broker at {MQTT_BROKER}:{MQTT_PORT}")
        client.subscribe(MQTT_TOPIC)
        logger.info(f"📡 Subscribed to topic: {MQTT_TOPIC}")
    else:
        logger.error(f"❌ Failed to connect to MQTT broker, return code: {rc}")

def on_message(client, userdata, msg):
    """Callback when MQTT message received"""
    try:
        # Parse the MQTT payload
        payload = json.loads(msg.payload.decode('utf-8'))
        logger.info(f"📩 Received MQTT message: {payload}")
        
        # Validate required fields
        required_fields = ['well_id', 'anomaly_type']
        missing_fields = [f for f in required_fields if f not in payload]
        if missing_fields:
            logger.error(f"❌ Missing required fields: {missing_fields}")
            return
        
        # Add defaults for optional fields
        if 'intensity' not in payload:
            payload['intensity'] = 0.7
        if 'duration_m' not in payload:
            payload['duration_m'] = 5
        if 'variability' not in payload:
            payload['variability'] = 0.1
        
        # Forward to simulator via HTTP POST
        logger.info(f"🚀 Forwarding to simulator: {SIMULATOR_URL}")
        response = requests.post(
            SIMULATOR_URL,
            json=payload,
            timeout=10
        )
        
        if response.status_code == 200:
            result = response.json()
            logger.info(f"✅ Simulator response: {result}")
        else:
            logger.error(f"❌ Simulator error {response.status_code}: {response.text}")
            
    except json.JSONDecodeError as e:
        logger.error(f"❌ Invalid JSON in MQTT message: {e}")
    except requests.RequestException as e:
        logger.error(f"❌ Failed to forward to simulator: {e}")
    except Exception as e:
        logger.error(f"❌ Unexpected error: {e}")

def on_disconnect(client, userdata, disconnect_flags, reason_code, properties):
    """Callback when disconnected from MQTT broker"""
    rc = reason_code
    logger.warning(f"⚠️ Disconnected from MQTT broker, return code: {rc}")
    if rc != 0:
        logger.info("🔄 Attempting to reconnect...")

def main():
    """Main entry point"""
    logger.info("🚀 Starting MQTT-to-HTTP Gateway")
    logger.info(f"   MQTT Broker: {MQTT_BROKER}:{MQTT_PORT}")
    logger.info(f"   MQTT Topic: {MQTT_TOPIC}")
    logger.info(f"   Simulator URL: {SIMULATOR_URL}")
    
    # Create MQTT client (VERSION2) with explicit ID
    client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="gateway-converter")
    client.on_connect = on_connect
    client.on_message = on_message
    client.on_disconnect = on_disconnect
    
    # Connect to broker with retry logic
    max_retries = 10
    retry_delay = 2
    
    for attempt in range(max_retries):
        try:
            logger.info(f"🔌 Connecting to MQTT broker (attempt {attempt + 1}/{max_retries})...")
            client.connect(MQTT_BROKER, MQTT_PORT, keepalive=60)
            break
        except Exception as e:
            logger.error(f"❌ Connection failed: {e}")
            if attempt < max_retries - 1:
                time.sleep(retry_delay)
                retry_delay = min(retry_delay * 2, 60)  # Exponential backoff, max 60s
            else:
                logger.error("❌ Max retries reached, exiting")
                return
    
    # Start the loop
    try:
        logger.info("✓ Gateway running, waiting for MQTT messages...")
        client.loop_forever()
    except KeyboardInterrupt:
        logger.info("🛑 Shutting down gateway...")
        client.disconnect()

if __name__ == "__main__":
    main()
