import 'dart:io';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

/// Native TCP/TLS MQTT client builder for Android, Windows, iOS, macOS, and Linux.
MqttClient createPlatformMqttClient({
  required String host,
  required int port,
  required bool useTls,
  required String clientId,
}) {
  final client = MqttServerClient.withPort(host, clientId, port);
  if (useTls) {
    client.secure = true;
    client.securityContext = SecurityContext.defaultContext;
  }
  return client;
}

String describePlatformConnectException(
  Object error, {
  required int port,
  required bool useTls,
}) {
  if (error is SocketException) {
    if (port == 8883 && !useTls) {
      return 'Gagal menjangkau broker: Port 8883 memerlukan sakelar TLS aktif.';
    }
    if (port == 1883 && useTls) {
      return 'Gagal menjangkau broker: Port 1883 umumnya non-TLS (matikan sakelar TLS).';
    }
    return 'Gagal menjangkau broker (${error.message}). Periksa koneksi internet & alamat host.';
  }
  if (error is HandshakeException) {
    return 'Gagal jabat tangan TLS/SSL. Pastikan port 8883 adalah broker TLS (mis. HiveMQ Cloud), atau matikan TLS untuk port 1883.';
  }
  return 'Gagal terhubung ke broker ($error).';
}
