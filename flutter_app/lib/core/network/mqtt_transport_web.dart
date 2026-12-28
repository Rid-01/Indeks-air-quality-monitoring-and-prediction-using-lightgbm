import 'package:mqtt_client/mqtt_browser_client.dart';
import 'package:mqtt_client/mqtt_client.dart';

/// Browser WebSocket MQTT client builder for Flutter Web (Chrome/Edge).
/// Automatically maps standard TCP/TLS MQTT ports (1883 / 8883) to HiveMQ's
/// WebSocket ports (8000 ws / 8884 wss on path `/mqtt`) so the exact same
/// settings used by ESP32 work directly inside Chrome!
MqttClient createPlatformMqttClient({
  required String host,
  required int port,
  required bool useTls,
  required String clientId,
}) {
  int wsPort = port;
  bool secureWs = useTls;

  // Map raw TCP ports (unsupported in browsers) to standard MQTT-over-WebSocket ports
  if (port == 1883) {
    // Public HiveMQ supports wss://broker.hivemq.com:8884/mqtt and ws://...:8000/mqtt;
    // prefer wss:8884 so browsers never block mixed content!
    wsPort = useTls ? 8884 : 8000;
    secureWs = useTls;
  } else if (port == 8883) {
    // HiveMQ Cloud & standard brokers expose Secure WebSockets on port 8884
    wsPort = 8884;
    secureWs = true;
  } else if (port == 8884) {
    secureWs = true;
  }

  final scheme = secureWs ? 'wss' : 'ws';
  final wsUrl = '$scheme://$host/mqtt';

  final client = MqttBrowserClient.withPort(wsUrl, clientId, wsPort);
  client.websocketProtocols = MqttClientConstants.protocolsSingleDefault;
  return client;
}

String describePlatformConnectException(
  Object error, {
  required int port,
  required bool useTls,
}) {
  return 'Koneksi WebSocket MQTT di browser gagal ($error). '
      'Untuk HiveMQ Publik di Chrome gunakan port 1883/8000 (non-TLS) atau 8884 (TLS); '
      'untuk HiveMQ Cloud gunakan TLS aktif (otomatis memakai wss port 8884).';
}
