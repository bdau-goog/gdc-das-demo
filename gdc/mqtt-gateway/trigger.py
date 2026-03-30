#!/usr/bin/env python3
import argparse
import json
import os
import sys
import time
import paho.mqtt.client as mqtt

# Default Configuration
DEFAULT_BROKER = "localhost"
DEFAULT_PORT = 31884
TOPIC = "demo/trigger"

def send_trigger(args):
    try:
        # Create client (Use VERSION2 to avoid deprecation warnings)
        # Add unique ID to avoid <unknown> in broker logs and prevent session conflict
        client_id = f"trigger-{int(time.time())}"
        client = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id=client_id)
        
        # Connect
        print(f"🔌 Connecting to {args.broker}:{args.port} (ID: {client_id})...")
        client.connect(args.broker, args.port, 60)
        client.loop_start()
        
        # Build payload
        payload = {
            "well_id": args.well_id,
            "anomaly_type": args.type,
            "intensity": args.intensity,
            "duration_m": args.duration
        }
        
        if hasattr(args, 'token') and args.token:
            print(f"🔐 Adding Auth Token: {args.token[:4]}...{args.token[-4:]}")
            payload['token'] = args.token
        
        # Publish
        print(f"📤 Sending Trigger to {TOPIC}:")
        print(json.dumps(payload, indent=2))

        info = client.publish(TOPIC, json.dumps(payload), qos=1)
        info.wait_for_publish()

        # Disconnect (Sleep to ensure network flush on flaky GDC connections)
        time.sleep(1.0)
        client.loop_stop()
        client.disconnect()
        print("✅ Sent successfully!")
        
    except ConnectionRefusedError:
        print(f"❌ Connection refused. Is the broker running at {args.broker}:{args.port}?")
        print("   If running locally, ensure you have port-forwarding active:")
        print("   kubectl port-forward -n gdc-das-dev service/mqtt-gateway 31884:1883")
    except Exception as e:
        print(f"❌ Error: {e}")
        sys.exit(1)

def main():
    parser = argparse.ArgumentParser(description="Trigger DAS Simulator Events via MQTT")
    
    parser.add_argument("--broker", default=DEFAULT_BROKER, help=f"MQTT Broker Host (default: {DEFAULT_BROKER})")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"MQTT Broker Port (default: {DEFAULT_PORT})")
    
    parser.add_argument("--well-id", default="INJ-01", help="Target Well ID (default: INJ-01)")
    parser.add_argument("--type", required=True,
                        choices=["microseismic_local", "microseismic_regional",
                                 "surface_casing_leak", "aquifer_breach", "packer_bypass"],
                        help="Anomaly Type (Required)")
    parser.add_argument("--intensity", type=float, default=1.5, help="Event Intensity (default: 1.5)")
    parser.add_argument("--duration", type=int, default=5, help="Duration in minutes (default: 5)")
    parser.add_argument("--token", default=None, help="Security token to include in payload (overrides env/file lookup)")

    args = parser.parse_args()

    # VALIDATION LOGIC
    # 1. Microseismic Regional: Force FIELD well_id
    if args.type == "microseismic_regional":
        print(f"🌍 Regional Event selected. Forcing well_id='FIELD' (ignoring '{args.well_id}').")
        args.well_id = "FIELD"
    
    # 2. Microseismic Local: Require specific Well ID
    if args.type == "microseismic_local" and args.well_id == "FIELD":
        print("❌ Error: microseismic_local requires a specific --well-id.")
        sys.exit(1)

    # 3. Pressure Leak: Require Duration (Logic check, though argparse default is 5)
    SUSTAINED_TYPES = ["surface_casing_leak", "aquifer_breach", "packer_bypass"]
    if args.type in SUSTAINED_TYPES:
        # Just a log confirmation
        print(f"💧 Pressure Leak ({args.type}) selected. Duration: {args.duration}m")

    # Token resolution priority:
    #   1. --token CLI arg (explicit, highest priority)
    #   2. MQTT_TOKEN env var (set by validate scripts)
    #   3. Filesystem fallback (token.txt, /secrets/token, ~/gdc-keys/...)
    if not args.token:
        args.token = os.getenv("MQTT_TOKEN")
    if not args.token:
        for path in ["token.txt", "/secrets/token",
                     os.path.expanduser("~/gdc-keys/das-security-token.txt")]:
            if os.path.exists(path):
                try:
                    with open(path, 'r') as f:
                        args.token = f.read().strip()
                    break
                except:
                    pass
    
    send_trigger(args)

if __name__ == "__main__":
    main()
