import os
import json
import logging
from google.cloud import pubsub_v1

logger = logging.getLogger("pubsub-publisher")

class HotEventPublisher:
    def __init__(self, project_id=None, topic_name="das-hot-events"):
        self.project_id = project_id or os.getenv("GCP_PROJECT")
        self.topic_name = topic_name
        self.publisher = pubsub_v1.PublisherClient()
        self.topic_path = self.publisher.topic_path(self.project_id, topic_name)
        logger.info(f"📢 Pub/Sub Publisher initialized: {self.topic_path}")
        
    def publish_event(self, event_data):
        """
        Publish hot event to Pub/Sub.
        
        Args:
            event_data (dict): Event payload
        
        Returns:
            bool: True if successful, False otherwise
        """
        try:
            message_bytes = json.dumps(event_data).encode('utf-8')
            future = self.publisher.publish(self.topic_path, message_bytes)
            message_id = future.result(timeout=5)
            logger.info(f"📢 Published to Pub/Sub: {event_data.get('event_id', 'UNKNOWN')} (msg_id={message_id})")
            return True
        except Exception as e:
            logger.error(f"❌ Pub/Sub publish failed: {e}")
            return False