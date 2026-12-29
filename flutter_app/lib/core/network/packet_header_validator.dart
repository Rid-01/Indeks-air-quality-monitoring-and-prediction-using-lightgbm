import 'dart:convert';

/// Parsed and verified `IAQ-RTOS/1.1` packet header (`hdr`).
class PacketHeaderInfo {
  final String proto;
  final String src;
  final int seq;
  final int qos;
  final String chipId;
  final String chk;

  const PacketHeaderInfo({
    required this.proto,
    required this.src,
    required this.seq,
    required this.qos,
    required this.chipId,
    required this.chk,
  });
}

/// Result of gatekeeper packet header verification.
class HeaderVerifyResult {
  final bool valid;
  final String reason;
  final PacketHeaderInfo? header;
  final Map<String, dynamic>? payload;

  const HeaderVerifyResult.ok(this.header, [this.payload])
      : valid = true,
        reason = 'ok';

  const HeaderVerifyResult.rejected(this.reason)
      : valid = false,
        header = null,
        payload = null;
}

/// Bit-exact `IAQ-RTOS/1.1` header builder and validator shared across Android, Desktop, and Web.
class PacketHeaderValidator {
  static const String protoVersion = 'IAQ-RTOS/1.1';
  static const String protoSalt = 'IAQ2026';

  static const String srcEsp32Hw = 'esp32_hw';
  static const String srcPySim = 'py_sim';
  static const String srcAppSim = 'app_sim';

  static const Set<String> _allowedSimSources = {
    srcEsp32Hw,
    srcPySim,
    srcAppSim,
  };

  /// True when `deviceId` belongs to the `sim-*` simulation namespace.
  static bool isSimulationDevice(String deviceId) =>
      deviceId.trim().toLowerCase().startsWith('sim-');

  /// Compute 32-bit FNV-1a checksum in a JS-safe manner (intermediate values < 2^41 << 2^53).
  static String computeFnv1aHex(String canonical) {
    int h = 0x811C9DC5;
    final bytes = utf8.encode(canonical);
    for (final b in bytes) {
      h = (h ^ b) & 0xFFFFFFFF;
      // Multiply by 0x01000193 = (1 << 24) + 0x0193 without exceeding JS MAX_SAFE_INTEGER
      final hi = ((h & 0xFF) << 24) & 0xFFFFFFFF;
      final lo = (h * 0x0193) & 0xFFFFFFFF;
      h = (hi + lo) & 0xFFFFFFFF;
    }
    return h.toRadixString(16).toUpperCase().padLeft(8, '0');
  }

  /// Build 3-bit sensor presence bitmask: bit2 (4) = MH-Z19C, bit1 (2) = DHT11, bit0 (1) = Sharp Dust.
  static int extractSensorMask(Map<String, dynamic> data) {
    final sOk = data['sensor_ok'];
    bool mhzOk;
    bool dhtOk;
    bool dustOk;
    if (sOk is Map) {
      mhzOk = (sOk['mhz19c'] ?? sOk['ens160']) == true;
      dhtOk = (sOk['dht11'] ?? sOk['aht21']) == true;
      dustOk = sOk['dust'] == true;
    } else {
      mhzOk = data['eco2_ppm'] != null || data['eco2'] != null;
      dhtOk = (data['temp_c'] != null || data['temp'] != null) &&
          (data['rh'] != null || data['hum'] != null);
      dustOk = data['dust_ugm3'] != null ||
          data['dust'] != null ||
          data['pm25'] != null;
    }
    return (mhzOk ? 4 : 0) | (dhtOk ? 2 : 0) | (dustOk ? 1 : 0);
  }

  /// Build signed `hdr` map for simulation loopback packets (`sim-*` devices only).
  static Map<String, dynamic> buildSimTelemetryHeader({
    required String deviceId,
    required int seq,
    required int ts,
    required bool valid,
    int sensorMask = 7,
    String src = srcAppSim,
    String chipId = 'APPSIM',
    int qos = 1,
  }) {
    final chipNorm = chipId.trim().toUpperCase();
    final validBit = valid ? 1 : 0;
    final canonical =
        'T|$protoVersion|$src|$deviceId|$seq|$ts|$validBit|$sensorMask|$chipNorm|$protoSalt';
    return {
      'proto': protoVersion,
      'src': src,
      'seq': seq,
      'qos': qos,
      'chip_id': chipNorm,
      'chk': computeFnv1aHex(canonical),
    };
  }

  static HeaderVerifyResult _validateCommonHeader(
    Map<String, dynamic> data,
    String expectedDeviceId, {
    required bool allowZeroSeq,
  }) {
    final rawHdr = data['hdr'];
    if (rawHdr is! Map) {
      return const HeaderVerifyResult.rejected('Header paket (hdr) tidak ada');
    }

    for (final key in const ['proto', 'src', 'seq', 'chip_id', 'chk']) {
      if (!rawHdr.containsKey(key) ||
          rawHdr[key] == null ||
          rawHdr[key].toString().trim().isEmpty) {
        return HeaderVerifyResult.rejected('Header tidak lengkap ($key kosong)');
      }
    }

    final proto = rawHdr['proto'].toString().trim();
    if (proto != protoVersion) {
      return HeaderVerifyResult.rejected('Versi protokol tidak cocok ($proto)');
    }

    final payloadDev = (data['device_id'] ?? '').toString().trim();
    if (payloadDev != expectedDeviceId) {
      return HeaderVerifyResult.rejected(
        'device_id tidak cocok ($payloadDev != $expectedDeviceId)',
      );
    }

    final src = rawHdr['src'].toString().trim();
    if (isSimulationDevice(expectedDeviceId)) {
      if (!_allowedSimSources.contains(src)) {
        return HeaderVerifyResult.rejected('Sumber paket simulasi tidak sah ($src)');
      }
    } else if (src != srcEsp32Hw) {
      return HeaderVerifyResult.rejected(
        'Perangkat fisik hanya menerima header esp32_hw (ditolak: $src)',
      );
    }

    final rawSeq = rawHdr['seq'];
    final int? seq = rawSeq is num
        ? rawSeq.toInt()
        : int.tryParse(rawSeq.toString().trim());
    final minSeq = allowZeroSeq ? 0 : 1;
    if (seq == null || seq < minSeq) {
      return HeaderVerifyResult.rejected('Nomor urut paket (seq) tidak valid');
    }

    final chk = rawHdr['chk'].toString().trim().toUpperCase();
    if (chk.length != 8) {
      return const HeaderVerifyResult.rejected('Format checksum (chk) tidak valid');
    }

    final rawQos = rawHdr['qos'];
    final qos = rawQos is num
        ? rawQos.toInt()
        : (int.tryParse(rawQos?.toString() ?? '1') ?? 1);

    return HeaderVerifyResult.ok(
      PacketHeaderInfo(
        proto: proto,
        src: src,
        seq: seq,
        qos: qos,
        chipId: rawHdr['chip_id'].toString().trim().toUpperCase(),
        chk: chk,
      ),
      data,
    );
  }

  /// Verify completeness, hardware origin, and FNV-1a checksum of a `/telemetry` JSON map.
  static HeaderVerifyResult verifyTelemetryPacket(
    Map<String, dynamic> data,
    String expectedDeviceId,
  ) {
    final common = _validateCommonHeader(
      data,
      expectedDeviceId,
      allowZeroSeq: false,
    );
    if (!common.valid || common.header == null) return common;

    final rawTs = data['ts'];
    final int? ts =
        rawTs is num ? rawTs.toInt() : int.tryParse(rawTs?.toString() ?? '');
    if (ts == null) {
      return const HeaderVerifyResult.rejected('Timestamp (ts) tidak valid');
    }

    final hdr = common.header!;
    final rawValid = data['valid'];
    final bool isValidFlag = rawValid == null
        ? true
        : (rawValid == true || rawValid == 1 || rawValid == 'true');
    final mask = extractSensorMask(data);
    final effectiveValid = isValidFlag && (mask == 7);

    final candidateBits = <int>{
      isValidFlag ? 1 : 0,
      effectiveValid ? 1 : 0,
    };
    for (final vBit in candidateBits) {
      final canonical =
          'T|${hdr.proto}|${hdr.src}|$expectedDeviceId|${hdr.seq}|$ts|$vBit|$mask|${hdr.chipId}|$protoSalt';
      if (computeFnv1aHex(canonical) == hdr.chk) {
        return HeaderVerifyResult.ok(hdr, data);
      }
    }
    return const HeaderVerifyResult.rejected('Checksum header telemetri tidak cocok');
  }

  /// Verify completeness, hardware origin, and FNV-1a checksum of a `/status` raw payload.
  static HeaderVerifyResult verifyStatusPacket(
    String rawText,
    String expectedDeviceId,
  ) {
    final trimmed = rawText.trim();
    if (!trimmed.startsWith('{')) {
      return const HeaderVerifyResult.rejected(
        'Status teks lama tanpa header JSON ditolak',
      );
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(trimmed);
    } catch (_) {
      return const HeaderVerifyResult.rejected('JSON status rusak');
    }
    if (decoded is! Map<String, dynamic>) {
      return const HeaderVerifyResult.rejected('Payload status bukan objek JSON');
    }

    final common = _validateCommonHeader(
      decoded,
      expectedDeviceId,
      allowZeroSeq: true,
    );
    if (!common.valid || common.header == null) return common;

    final statusNorm = (decoded['status'] ?? '').toString().trim().toLowerCase();
    if (statusNorm != 'online' && statusNorm != 'offline') {
      return HeaderVerifyResult.rejected('Nilai status tidak dikenal ($statusNorm)');
    }

    final hdr = common.header!;
    final canonical =
        'S|${hdr.proto}|${hdr.src}|$expectedDeviceId|${hdr.seq}|$statusNorm|${hdr.chipId}|$protoSalt';
    if (computeFnv1aHex(canonical) != hdr.chk) {
      return const HeaderVerifyResult.rejected('Checksum header status tidak cocok');
    }
    return HeaderVerifyResult.ok(hdr, decoded);
  }

  /// Verify completeness, hardware origin, and FNV-1a checksum of an `/alert` JSON map.
  static HeaderVerifyResult verifyAlertPacket(
    Map<String, dynamic> data,
    String expectedDeviceId,
  ) {
    final common = _validateCommonHeader(
      data,
      expectedDeviceId,
      allowZeroSeq: false,
    );
    if (!common.valid || common.header == null) return common;

    final rawTs = data['ts'];
    final int? ts =
        rawTs is num ? rawTs.toInt() : int.tryParse(rawTs?.toString() ?? '');
    if (ts == null) {
      return const HeaderVerifyResult.rejected('Timestamp alert tidak valid');
    }

    final category = (data['category'] ?? '').toString().trim();
    final hdr = common.header!;
    final canonical =
        'A|${hdr.proto}|${hdr.src}|$expectedDeviceId|${hdr.seq}|$ts|$category|${hdr.chipId}|$protoSalt';
    if (computeFnv1aHex(canonical) != hdr.chk) {
      return const HeaderVerifyResult.rejected('Checksum header alert tidak cocok');
    }
    return HeaderVerifyResult.ok(hdr, data);
  }
}
