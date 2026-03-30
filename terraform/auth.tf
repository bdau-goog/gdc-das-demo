# ============================================================================
# DYNAMIC CREDENTIALS & SECRETS
# ============================================================================

# 1. Generate UI Basic Auth Credentials
resource "random_password" "demo_ui_password" {
  length  = 16
  special = true
}

locals {
  # Hash the password with bcrypt for Nginx basic auth
  htpasswd_content = "${var.demo_ui_username}:${bcrypt(random_password.demo_ui_password.result)}"
}

# 2. Generate MQTT Token
resource "random_password" "mqtt_token" {
  length  = 32
  special = false
}

# 3. Generate RabbitMQ password for the 'das-processor' user
resource "random_password" "rabbitmq_password" {
  length  = 24
  special = false   # RabbitMQ AMQP clients are sensitive to special chars in URLs
}

# 4. Generate Cloud SQL Postgres password
resource "random_password" "db_password" {
  length  = 24
  special = false   # Prevent parsing issues in connection strings
}

# ============================================================================
# SELF-SIGNED TLS FOR MQTT WEB-SOCKETS (WSS)
# ============================================================================

# Create a Private Key for the Root CA
resource "tls_private_key" "ca" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

# Create a Root CA Certificate
resource "tls_self_signed_cert" "ca" {
  private_key_pem = tls_private_key.ca.private_key_pem

  subject {
    common_name  = "gdc-das-demo-ca"
    organization = "Altostrat Demo"
  }

  validity_period_hours = 8760 # 1 year
  is_ca_certificate     = true

  allowed_uses = [
    "cert_signing",
    "key_encipherment",
    "digital_signature",
  ]
}

# Create a Private Key for the MQTT Server
resource "tls_private_key" "mqtt_server" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

# Create a Certificate Request for the MQTT Server
resource "tls_cert_request" "mqtt_server" {
  private_key_pem = tls_private_key.mqtt_server.private_key_pem

  subject {
    common_name  = "mqtt-relay.gdc-das-dev.svc.cluster.local"
    organization = "Altostrat Demo"
  }

  dns_names = [
    "mqtt-relay",
    "mqtt-relay.gdc-das-dev",
    "mqtt-relay.gdc-das-dev.svc.cluster.local",
    "localhost"
  ]

  # For CE demos, we also want to allow connecting to the raw LoadBalancer IP,
  # so we must include the static IP in the SAN. We will pass this in from network.tf.
  ip_addresses = [
    google_compute_address.mqtt_relay_ip.address,
    "127.0.0.1"
  ]
}

# Sign the Server Certificate with our Root CA
resource "tls_locally_signed_cert" "mqtt_server" {
  cert_request_pem   = tls_cert_request.mqtt_server.cert_request_pem
  ca_private_key_pem = tls_private_key.ca.private_key_pem
  ca_cert_pem        = tls_self_signed_cert.ca.cert_pem

  validity_period_hours = 8760 # 1 year

  allowed_uses = [
    "key_encipherment",
    "digital_signature",
    "server_auth",
  ]
}
