#!/usr/bin/env python3
"""
MQTT Connectivity Diagnostic Tool
Tests if messages are reaching the MQTT broker and being delivered
"""

import paho.mqtt.client as mqtt
import json
import time
import sys
import argparse
from datetime import datetime

# Test results
received_messages = []
connection_status = {"connected": False, "subscribed": False}

def on_connect(client, userdata, flags, reason_code, properties):
    """Callback when connected"""
    rc = reason_code
    if rc == 0:
        print(f"✅ Connected to MQTT broker")
        connection_status["connected"] = True
        client.subscribe("demo/trigger")
        print(f"📡 Subscribed to demo/trigger")
        connection_status["subscribed"] = True
    else:
        print(f"❌ Connection failed: {rc}")
        sys.exit(1)

def on_message(client, userdata, msg):
    """Callback when message received"""
    try:
        payload = json.loads(msg.payload.decode('utf-8'))
        received_messages.append({
            'timestamp': datetime.now().isoformat(),
            'topic': msg.topic,
            'payload': payload
        })
        print(f"\n📩 RECEIVED MESSAGE:")
        print(f"   Topic: {msg.topic}")
        print(f"   Well: {payload.get('well_id')}")
        print(f"   Type: {payload.get('anomaly_type')}")
        print(f"   Payload: {json.dumps(payload, indent=2)}")
    except Exception as e:
        print(f"❌ Error parsing message: {e}")

def test_publish(broker, port, event_types):
    """Test publishing messages"""
    print(f"\n{'='*60}")
    print(f"🧪 MQTT Connectivity Test")
    print(f"{'='*60}")
    print(f"Broker: {broker}:{port}")
    print(f"Testing {len(event_types)} event types")
    print(f"{'='*60}\n")
    
    # Create subscriber client
    subscriber = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="test-subscriber")
    subscriber.on_connect = on_connect
    subscriber.on_message = on_message
    
    print("🔌 Connecting subscriber...")
    try:
        subscriber.connect(broker, port, 60)
    except Exception as e:
        print(f"❌ Failed to connect: {e}")
        sys.exit(1)
    
    subscriber.loop_start()
    
    # Wait for subscription
    time.sleep(2)
    
    if not connection_status["subscribed"]:
        print("❌ Failed to subscribe to topic")
        sys.exit(1)
    
    # Create publisher client
    publisher = mqtt.Client(mqtt.CallbackAPIVersion.VERSION2, client_id="test-publisher")
    
    print("\n🔌 Connecting publisher...")
    try:
        publisher.connect(broker, port, 60)
    except Exception as e:
        print(f"❌ Failed to connect publisher: {e}")
        subscriber.disconnect()
        sys.exit(1)
    
    print("✅ Publisher connected\n")
    
    # Publish test messages
    print(f"📤 Publishing {len(event_types)} test messages...")
    print(f"{'='*60}\n")
    
    for idx, event_type in enumerate(event_types, 1):
        payload = {
            "well_id": "INJ-01",
            "anomaly_type": event_type,
            "intensity": 1.5,
            "duration_m": 5,
            "test_id": f"test-{idx}",
            "timestamp": datetime.now().isoformat()
        }
        
        print(f"[{idx}/{len(event_types)}] Publishing: {event_type}")
        
        try:
            result = publisher.publish("demo/trigger", json.dumps(payload))
            if result.rc == 0:
                print(f"    ✅ Published successfully (mid: {result.mid})")
            else:
                print(f"    ❌ Publish failed: {result.rc}")
        except Exception as e:
            print(f"    ❌ Exception: {e}")
        
        time.sleep(1)  # Small delay between messages
    
    print(f"\n{'='*60}")
    print("⏳ Waiting 5 seconds for message delivery...")
    print(f"{'='*60}\n")
    time.sleep(5)
    
    # Results
    publisher.disconnect()
    subscriber.loop_stop()
    subscriber.disconnect()
    
    print(f"\n{'='*60}")
    print("📊 TEST RESULTS")
    print(f"{'='*60}")
    print(f"Messages Published: {len(event_types)}")
    print(f"Messages Received:  {len(received_messages)}")
    
    if len(received_messages) == len(event_types):
        print(f"\n✅ SUCCESS: All messages delivered!")
    else:
        print(f"\n❌ FAILURE: {len(event_types) - len(received_messages)} messages lost!")
        
        # Identify missing messages
        sent_types = set(event_types)
        received_types = set([m['payload']['anomaly_type'] for m in received_messages])
        missing_types = sent_types - received_types
        
        if missing_types:
            print(f"\n❌ Missing event types:")
            for et in missing_types:
                print(f"   - {et}")
    
    print(f"{'='*60}\n")
    
    # Detailed breakdown
    if received_messages:
        print("📋 Received Messages:")
        for i, msg in enumerate(received_messages, 1):
            print(f"  {i}. {msg['payload']['anomaly_type']} (test_id: {msg['payload']['test_id']})")
    
    return len(received_messages) == len(event_types)

def main():
    parser = argparse.ArgumentParser(description="Test MQTT connectivity for DAS event triggers")
    parser.add_argument("--broker", default="localhost", help="MQTT broker host")
    parser.add_argument("--port", type=int, default=1883, help="MQTT broker port")
    parser.add_argument("--test", choices=["all", "microseismic", "leaks"], default="all",
                       help="Which event types to test")
    
    args = parser.parse_args()
    
    # Define test event types
    leak_types = ["surface_casing_leak", "aquifer_breach", "packer_bypass"]
    
    if args.test == "all":
        event_types = microseismic_types + leak_types
    elif args.test == "microseismic":
        event_types = microseismic_types
    else:  # leaks
        event_types = leak_types
    
    success = test_publish(args.broker, args.port, event_types)
    
    sys.exit(0 if success else 1)

if __name__ == "__main__":
    main()