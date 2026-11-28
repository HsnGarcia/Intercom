import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:typed_data/typed_buffers.dart';
import 'package:udp/udp.dart';
import '../models/rider_peer.dart';

/// Coordina la malla de voz entre teléfonos:
/// - Etapa 1 (Con Internet): Relé MQTT de baja latencia (broker.emqx.io) para garantizar
///   conectividad y audio extremo a extremo entre cualquier teléfono.
/// - Etapa 2 (Sin Internet): MultipeerConnectivity (iOS) y BLE + Wi-Fi Direct + UDP (Android).
class MeshBridge {
  static const MethodChannel _meshChannel =
      MethodChannel('com.motointercom.app/mesh');
  static const EventChannel _meshEventsChannel =
      EventChannel('com.motointercom.app/mesh_events');

  static const int audioUdpPort = 45454;

  UDP? _udpSocket;
  MqttServerClient? _mqttClient;
  bool _mqttConnected = false;
  final Set<String> _localMultipeerIds = {};

  StreamSubscription<List<ScanResult>>? _bleScanSub;
  StreamSubscription<dynamic>? _nativeMeshSub;
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _mqttSub;
  Timer? _heartbeatTimer;

  final Map<String, RiderPeer> _peers = {};
  final StreamController<List<RiderPeer>> _peersController =
      StreamController<List<RiderPeer>>.broadcast();

  Stream<List<RiderPeer>> get peersStream => _peersController.stream;
  void Function(String senderId, Uint8List audioPayload)? onAudioPacketReceived;
  VoidCallback? onPacketSent;
  VoidCallback? onPacketReceived;
  void Function(String message)? onTransportStatus;

  final String _myId = 'rider_${DateTime.now().millisecondsSinceEpoch % 100000}';
  String _myAlias = 'Piloto';
  String _groupCode = 'RODA-01';
  int _seqNumber = 0;

  String get _audioTopic => 'motomesh/v1/$_groupCode/audio';
  String get _heartbeatTopic => 'motomesh/v1/$_groupCode/heartbeat';

  Future<void> startOfflineMesh({
    required String groupCode,
    required String myAlias,
  }) async {
    _groupCode = groupCode.trim().toUpperCase();
    _myAlias = myAlias;

    await _startUdpTransport();

    if (Platform.isIOS) {
      await _startIosMultipeerMesh();
    } else {
      await _startBleDiscovery();
      if (Platform.isAndroid) {
        try {
          await _meshChannel.invokeMethod('ensureWifiDirectGroup', {
            'groupCode': _groupCode,
            'alias': _myAlias,
          });
        } catch (_) {}
      }
    }

    // Etapa 1: Conectar relé MQTT si hay internet (no bloquea si estamos offline)
    unawaited(_connectMqttRelay());

    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _broadcastHeartbeat(),
    );
  }

  Future<void> _connectMqttRelay() async {
    try {
      _mqttClient?.disconnect();
      final client = MqttServerClient('broker.emqx.io', 'mm_$_myId');
      client.port = 1883;
      client.keepAlivePeriod = 20;
      client.logging(on: false);
      client.connectTimeoutPeriod = 4000;

      client.onDisconnected = () {
        _mqttConnected = false;
      };

      await client.connect();
      if (client.connectionStatus?.state == MqttConnectionState.connected) {
        _mqttClient = client;
        _mqttConnected = true;
        client.subscribe(_audioTopic, MqttQos.atMostOnce);
        client.subscribe(_heartbeatTopic, MqttQos.atMostOnce);

        await _mqttSub?.cancel();
        _mqttSub = client.updates?.listen((messages) {
          for (final msg in messages) {
            final rec = msg.payload as MqttPublishMessage;
            final bytes = Uint8List.fromList(rec.payload.message);
            if (msg.topic == _audioTopic) {
              _handleMqttAudio(bytes);
            } else if (msg.topic == _heartbeatTopic) {
              _handleMqttHeartbeat(bytes);
            }
          }
        });

        onTransportStatus?.call('Conectado (Modo Internet + P2P)');
        _broadcastHeartbeat();
      }
    } catch (_) {
      _mqttConnected = false;
    }
  }

  void _handleMqttAudio(Uint8List data) {
    if (data.length < 3) return;
    final idLen = data[0];
    if (data.length <= 1 + idLen) return;
    final senderId = utf8.decode(data.sublist(1, 1 + idLen));
    if (senderId == _myId) return;

    final audioPayload = Uint8List.sublistView(data, 1 + idLen);
    onPacketReceived?.call();
    onAudioPacketReceived?.call(senderId, audioPayload);

    final existing = _peers[senderId];
    if (existing != null) {
      _upsertPeer(existing.copyWith(
        isSpeaking: true,
        lastSeen: DateTime.now(),
      ));
    }
  }

  void _handleMqttHeartbeat(Uint8List data) {
    try {
      final jsonMap = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
      final senderId = jsonMap['id'] as String? ?? '';
      if (senderId.isEmpty || senderId == _myId) return;
      _upsertPeer(
        RiderPeer(
          id: senderId,
          alias: jsonMap['alias'] as String? ?? 'Piloto',
          rssi: -45,
          lastSeen: DateTime.now(),
        ),
      );
    } catch (_) {}
  }

  Future<void> _startIosMultipeerMesh() async {
    await _nativeMeshSub?.cancel();
    _nativeMeshSub =
        _meshEventsChannel.receiveBroadcastStream().listen((event) {
      if (event is! Map) return;
      final type = event['event'] as String?;
      final peerId = event['peerId'] as String? ?? '';
      if (peerId.isEmpty) return;

      if (type == 'peerState') {
        final state = event['state'] as String? ?? 'disconnected';
        final alias = event['alias'] as String? ?? peerId;
        if (state == 'connected') {
          _localMultipeerIds.add(peerId);
          _upsertPeer(
            RiderPeer(
              id: peerId,
              alias: alias,
              rssi: -55,
              lastSeen: DateTime.now(),
            ),
          );
        } else if (state == 'disconnected') {
          _localMultipeerIds.remove(peerId);
          if (!_mqttConnected) {
            _peers.remove(peerId);
            _peersController.add(_peers.values.toList());
          }
        }
      } else if (type == 'audio') {
        final audio = event['data'];
        if (audio is Uint8List) {
          onPacketReceived?.call();
          onAudioPacketReceived?.call(peerId, audio);
          final existing = _peers[peerId];
          if (existing != null) {
            _upsertPeer(existing.copyWith(
              isSpeaking: true,
              lastSeen: DateTime.now(),
            ));
          }
        }
      }
    });

    try {
      await _meshChannel.invokeMethod('startMultipeerMesh', {
        'groupCode': _groupCode,
        'alias': _myAlias,
      });
    } catch (_) {}
  }

  Future<void> stopOfflineMesh() async {
    _heartbeatTimer?.cancel();
    await _bleScanSub?.cancel();
    await _nativeMeshSub?.cancel();
    await _mqttSub?.cancel();
    _nativeMeshSub = null;
    _mqttClient?.disconnect();
    _mqttClient = null;
    _mqttConnected = false;

    if (!Platform.isIOS) {
      try {
        await FlutterBluePlus.stopScan();
      } catch (_) {}
    }
    _udpSocket?.close();
    _udpSocket = null;
    _localMultipeerIds.clear();
    _peers.clear();
    _peersController.add([]);

    try {
      await _meshChannel.invokeMethod('leaveWifiDirectGroup');
    } catch (_) {}
  }

  Future<void> _startUdpTransport() async {
    try {
      _udpSocket?.close();
      _udpSocket = await UDP.bind(Endpoint.any(port: const Port(audioUdpPort)));
      _udpSocket!.asStream().listen((datagram) {
        if (datagram == null || datagram.data.length < 4) return;
        _handleIncomingDatagram(datagram);
      });
    } catch (_) {}
  }

  Future<void> _startBleDiscovery() async {
    await _bleScanSub?.cancel();
    _bleScanSub = FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        final name = r.advertisementData.advName;
        if (name.startsWith('MM:$_groupCode:')) {
          final parts = name.split(':');
          final peerId = r.device.remoteId.str;
          final alias = parts.length >= 3 ? parts[2] : 'Moto';
          _upsertPeer(
            RiderPeer(
              id: peerId,
              alias: alias,
              rssi: r.rssi,
              lastSeen: DateTime.now(),
            ),
          );
        }
      }
    });

    await FlutterBluePlus.startScan(
      timeout: const Duration(seconds: 15),
      androidScanMode: AndroidScanMode.lowLatency,
    );
  }

  void sendVoiceFrame(Uint8List frame) {
    onPacketSent?.call();

    // Si hay conexión directa Multipeer en iOS, priorizarla (cero latencia de nube)
    if (Platform.isIOS && _localMultipeerIds.isNotEmpty) {
      _meshChannel.invokeMethod('sendMultipeerAudio', frame).catchError((_) {});
      return;
    }

    if (_mqttConnected && _mqttClient != null) {
      final idBytes = utf8.encode(_myId);
      final builder = BytesBuilder()
        ..addByte(idBytes.length)
        ..add(idBytes)
        ..add(frame);
      final buffer = Uint8Buffer()..addAll(builder.toBytes());
      try {
        _mqttClient!.publishMessage(
          _audioTopic,
          MqttQos.atMostOnce,
          buffer,
        );
        return;
      } catch (_) {}
    }

    if (Platform.isIOS) {
      _meshChannel.invokeMethod('sendMultipeerAudio', frame).catchError((_) {});
    }

    final socket = _udpSocket;
    if (socket == null) return;

    final idBytes = utf8.encode(_myId);
    final header = BytesBuilder()
      ..addByte(0x01)
      ..addByte((_seqNumber >> 8) & 0xFF)
      ..addByte(_seqNumber & 0xFF)
      ..addByte(idBytes.length)
      ..add(idBytes)
      ..add(frame);

    _seqNumber = (_seqNumber + 1) & 0xFFFF;
    socket.send(
      header.toBytes(),
      Endpoint.broadcast(port: const Port(audioUdpPort)),
    );
  }

  void _broadcastHeartbeat() {
    if (_mqttConnected && _mqttClient != null) {
      final payload = utf8.encode(jsonEncode({
        'id': _myId,
        'alias': _myAlias,
        'group': _groupCode,
      }));
      final buffer = Uint8Buffer()..addAll(payload);
      try {
        _mqttClient!.publishMessage(
          _heartbeatTopic,
          MqttQos.atMostOnce,
          buffer,
        );
      } catch (_) {}
    }

    final socket = _udpSocket;
    if (socket != null) {
      final payload = utf8.encode(jsonEncode({
        'id': _myId,
        'alias': _myAlias,
        'group': _groupCode,
      }));

      final packet = BytesBuilder()
        ..addByte(0x02)
        ..add(payload);

      socket.send(
        packet.toBytes(),
        Endpoint.broadcast(port: const Port(audioUdpPort)),
      );
    }

    final cutoff = DateTime.now().subtract(const Duration(seconds: 10));
    _peers.removeWhere((_, peer) => peer.lastSeen.isBefore(cutoff));
    _peersController.add(_peers.values.toList());
  }

  void _handleIncomingDatagram(Datagram datagram) {
    final data = datagram.data;
    final type = data[0];

    if (type == 0x01 && data.length > 5 && !_mqttConnected) {
      final idLen = data[3];
      if (data.length <= 4 + idLen) return;
      final senderId = utf8.decode(data.sublist(4, 4 + idLen));
      if (senderId == _myId) return;

      final audioPayload = Uint8List.sublistView(data, 4 + idLen);
      onPacketReceived?.call();
      onAudioPacketReceived?.call(senderId, audioPayload);

      final existing = _peers[senderId];
      if (existing != null) {
        _upsertPeer(existing.copyWith(
          isSpeaking: true,
          ipAddress: datagram.address,
          lastSeen: DateTime.now(),
        ));
      }
    } else if (type == 0x02 && data.length > 2) {
      try {
        final jsonMap =
            jsonDecode(utf8.decode(data.sublist(1))) as Map<String, dynamic>;
        final senderId = jsonMap['id'] as String? ?? '';
        if (senderId.isEmpty || senderId == _myId) return;
        if (jsonMap['group'] != _groupCode) return;

        _upsertPeer(
          RiderPeer(
            id: senderId,
            alias: jsonMap['alias'] as String? ?? 'Piloto',
            ipAddress: datagram.address,
            lastSeen: DateTime.now(),
          ),
        );
      } catch (_) {}
    }
  }

  void _upsertPeer(RiderPeer peer) {
    _peers[peer.id] = peer;
    _peersController.add(_peers.values.toList());
  }

  void dispose() {
    _heartbeatTimer?.cancel();
    _bleScanSub?.cancel();
    _nativeMeshSub?.cancel();
    _mqttSub?.cancel();
    _mqttClient?.disconnect();
    _udpSocket?.close();
    _peersController.close();
  }
}
