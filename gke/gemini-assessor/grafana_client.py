import requests
import logging
import json
import os
import time

logger = logging.getLogger("grafana-client")

class GrafanaLiveClient:
    def __init__(self, url=None, user=None, password=None, token=None):
        self.url = url or os.getenv("GRAFANA_URL", "http://grafana:3000")
        self.user = user or os.getenv("GRAFANA_USER", "admin")
        self.password = password or os.getenv("GRAFANA_PASSWORD", "")
        self.token = token or os.getenv("GRAFANA_TOKEN")
        self.session = requests.Session()
        
    def push_event(self, event_data):
        """
        Push event to Grafana Live Stream using InfluxDB Line Protocol.
        Target: /api/live/push/das_hot_events
        Channel: stream/das_hot_events
        """
        push_url = f"{self.url.rstrip('/')}/api/live/push/das_hot_events"
        
        # Convert to Influx Line Protocol
        # Format: measurement,tag=val,tag=val field=val,field=val timestamp
        
        # Escape tag values (comma, space, equal)
        def escape_tag(s):
            return str(s).replace(',', '\,').replace(' ', '\ ').replace('=', '\=')
            
        # Escape string field values (quote)
        def escape_string(s):
            return str(s).replace('"', '\\"')
            
        tags = [
            f"source_well={escape_tag(event_data.get('source_well', 'unknown'))}",
            f"classification={escape_tag(event_data.get('classification', 'unknown'))}",
            f"status={escape_tag(event_data.get('status', 'unknown'))}"
        ]
        tag_str = ",".join(tags)
        
        # Fields
        fields = [
            f"event_id=\"{escape_string(event_data.get('event_id', ''))}\"",
            f"duration_seconds={event_data.get('duration_seconds', 0)}",
            f"peak_magnitude={event_data.get('peak_magnitude', 0)}",
            f"stability_score={event_data.get('stability_score', 0)}",
            f"depth_m={event_data.get('depth_m', 0)}",
            f"assessment=\"{escape_string(event_data.get('assessment', ''))}\""
        ]
        field_str = ",".join(fields)
        
        # Timestamp (ns)
        ts_ns = int(time.time() * 1e9)
        
        payload = f"das_event,{tag_str} {field_str} {ts_ns}"
        
        headers = {
            "Content-Type": "text/plain"
        }
        
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        else:
            self.session.auth = (self.user, self.password)
            
        try:
            response = self.session.post(push_url, data=payload, headers=headers, timeout=2)
            
            if response.status_code == 200:
                logger.info(f"🚀 Pushed to Grafana Live: {event_data.get('event_id')}")
                return True
            else:
                logger.error(f"❌ Grafana Push Failed ({response.status_code}): {response.text}")
                return False
                
        except Exception as e:
            logger.error(f"❌ Grafana Connection Error: {e}")
            return False