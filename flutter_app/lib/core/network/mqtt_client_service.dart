import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:mqtt_client/mqtt_client.dart';

import 'mqtt_transport_io.dart'
    if (dart.library.js_interop) 'mqtt_transport_web.dart';

/// Connection lifecycle states exposed to the UI.
enum MqttLinkState {
  disconnected,
  connecting,
  connected,
  error,
}

/// Incoming MQTT message envelope (QoS 1 verified transport metadata included).
class MqttIncomingPacket {
  final String topic;
  final String payload;
  final DateTime receivedAt;
  final int qos;
  final bool dup;
  final bool retain;

  const MqttIncomingPacket({
    required this.topic,
    required this.payload,
    required this.receivedAt,
    this.qos = 1,
    this.dup = false,
    this.retain = false,
  });
}

/// Cross-platform MQTT client supporting:
/// - Android / Windows / iOS / Linux / macOS via TCP & TLS (ports 1883 / 8883)
/// - Chrome / Edge (Flutter Web) via WebSocket & WSS (auto-mapped to ports 8000 / 8884 `/mqtt`)
class MqttClientService {
  MqttClient? _client;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage?>>>? _updatesSub;

  final _stateController = StreamController<MqttLinkState>.broadcast();
  final _packetController = StreamController<MqttIncomingPacket>.broadcast();
  final _errorController = StreamController<String?>.broadcast();

  MqttLinkState _currentState = MqttLinkState.disconnected;
  String? _lastError;
  final Set<String> _activeTopics = <String>{};

  Stream<MqttLinkState> get stateStream => _stateController.stream;
  Stream<MqttIncomingPacket> get packetStream => _packetController.stream;
  Stream<String?> get errorStream => _errorController.stream;

  MqttLinkState get currentState => _currentState;
  String? get lastError => _lastError;
  List<String> get subscribedTopics => _activeTopics.toList(growable: false);

  void _emitState(MqttLinkState next, [String? errorMsg]) {
    _currentState = next;
    _lastError = errorMsg;
    if (!_stateController.isClosed) _stateController.add(next);
    if (!_errorController.isClosed) _errorController.add(errorMsg);
  }

  /// Normalize user-entered broker host (strips accidental scheme, path, or trailing port).
  static String sanitizeHost(String raw) {
    var cleaned = raw.trim();
    cleaned = cleaned.replaceFirst(RegExp(r'^(mqtts?|tcp|ssl|wss?)://'), '');
    if (cleaned.contains('/')) {
      cleaned = cleaned.split('/').first;
    }
    if (cleaned.contains(':')) {
      cleaned = cleaned.split(':').first;
    }
    return cleaned.trim();
  }

  Future<bool> connect({
    required String host,
    required int port,
    required bool useTls,
    String? username,
    String? password,
    List<String> initialTopics = const [],
  }) async {
    disconnect();

    final cleanHost = sanitizeHost(host);
    if (cleanHost.isEmpty) {
      _emitState(MqttLinkState.error, 'Alamat host broker MQTT belum diisi.');
      return false;
    }

    _emitState(MqttLinkState.connecting);

    final suffix = DateTime.now().millisecondsSinceEpoch % 1000000;
    final clientId = 'iaq_flutter_$suffix';

    final client = createPlatformMqttClient(
      host: cleanHost,
      port: port,
      useTls: useTls,
      clientId: clientId,
    );
    client.keepAlivePeriod = 25;
    client.connectTimeoutPeriod = 8000;
    client.autoReconnect = true;
    client.resubscribeOnAutoReconnect = true;
    client.setProtocolV311();
    client.logging(on: false);

    client.onDisconnected = () {
      debugPrint('[MQTT] Disconnected from $cleanHost:$port');
      if (_currentState != MqttLinkState.error) {
        _emitState(MqttLinkState.disconnected);
      }
    };

    client.onAutoReconnect = () {
      debugPrint('[MQTT] Attempting auto-reconnect...');
      _emitState(MqttLinkState.connecting);
    };

    client.onAutoReconnected = () {
      debugPrint('[MQTT] Auto-reconnected to $cleanHost:$port');
      _emitState(MqttLinkState.connected);
    };

    final connMessage = MqttConnectMessage()
        .withClientIdentifier(clientId)
        .startClean();
    client.connectionMessage = connMessage;

    final cleanUser = (username != null && username.trim().isNotEmpty)
        ? username.trim()
        : null;
    final cleanPass = (password != null && password.isNotEmpty)
        ? password
        : null;

    _client = client;

    try {
      await client.connect(cleanUser, cleanPass);
    } catch (e) {
      final returnCode = client.connectionStatus?.returnCode;
      String msg;
      if (returnCode == MqttConnectReturnCode.badUsernameOrPassword ||
          returnCode == MqttConnectReturnCode.notAuthorized) {
        msg = 'Username atau password MQTT ditolak oleh broker HiveMQ.';
      } else {
        msg = describePlatformConnectException(
          e,
          port: port,
          useTls: useTls,
        );
      }
      _emitState(MqttLinkState.error, msg);
      client.disconnect();
      return false;
    }

    if (client.connectionStatus?.state == MqttConnectionState.connected) {
      _updatesSub = client.updates?.listen((messages) {
        for (final msg in messages) {
          final pubMsg = msg.payload;
          if (pubMsg is MqttPublishMessage) {
            final text = utf8.decode(
              pubMsg.payload.message,
              allowMalformed: true,
            );
            if (!_packetController.isClosed) {
              _packetController.add(
                MqttIncomingPacket(
                  topic: msg.topic,
                  payload: text,
                  receivedAt: DateTime.now(),
                  qos: pubMsg.header?.qos.index ?? 1,
                  dup: pubMsg.header?.duplicate ?? false,
                  retain: pubMsg.header?.retain ?? false,
                ),
              );
            }
          }
        }
      });

      _activeTopics.clear();
      for (final t in initialTopics) {
        subscribe(t);
      }
      _emitState(MqttLinkState.connected);
      return true;
    } else {
      final code = client.connectionStatus?.returnCode;
      _emitState(
        MqttLinkState.error,
        'Koneksi ditolak broker (status: ${code?.name ?? "unknown"}).',
      );
      client.disconnect();
      return false;
    }
  }

  void subscribe(String topic) {
    final trimmed = topic.trim();
    if (trimmed.isEmpty) return;
    _activeTopics.add(trimmed);
    if (_client?.connectionStatus?.state == MqttConnectionState.connected) {
      _client!.subscribe(trimmed, MqttQos.atLeastOnce);
    }
  }

  bool publishJson(
    String topic,
    Map<String, dynamic> data, {
    bool retain = false,
  }) {
    return publishString(topic, jsonEncode(data), retain: retain);
  }

  bool publishString(
    String topic,
    String message, {
    bool retain = false,
  }) {
    if (_client?.connectionStatus?.state != MqttConnectionState.connected) {
      return false;
    }
    final builder = MqttClientPayloadBuilder();
    builder.addUTF8String(message);
    _client!.publishMessage(
      topic,
      MqttQos.atLeastOnce,
      builder.payload!,
      retain: retain,
    );
    return true;
  }

  void disconnect() {
    _updatesSub?.cancel();
    _updatesSub = null;
    _activeTopics.clear();
    try {
      _client?.autoReconnect = false;
      _client?.disconnect();
    } catch (_) {}
    _client = null;
    _emitState(MqttLinkState.disconnected);
  }

  void dispose() {
    disconnect();
    _stateController.close();
    _packetController.close();
    _errorController.close();
  }
}
