import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/audio/stream_models.dart';
import '../player/playback_service.dart';

/// Represents a remote Aura device (e.g. Android phone or Desktop).
@immutable
class AuraConnectDevice {
  final String id;
  final String name;
  final String type; // 'phone', 'desktop'
  final String outputRoute;
  final String ip;
  final int port;
  final DateTime lastSeen;

  const AuraConnectDevice({
    required this.id,
    required this.name,
    required this.type,
    required this.outputRoute,
    required this.ip,
    required this.port,
    required this.lastSeen,
  });

  AuraConnectDevice copyWith({
    String? id,
    String? name,
    String? type,
    String? outputRoute,
    String? ip,
    int? port,
    DateTime? lastSeen,
  }) {
    return AuraConnectDevice(
      id: id ?? this.id,
      name: name ?? this.name,
      type: type ?? this.type,
      outputRoute: outputRoute ?? this.outputRoute,
      ip: ip ?? this.ip,
      port: port ?? this.port,
      lastSeen: lastSeen ?? this.lastSeen,
    );
  }
}

/// Remote track metadata mirrored from the remote device.
@immutable
class AuraRemoteTrack {
  final String title;
  final String artist;
  final String album;
  final String artworkUrl;
  final String videoId;
  final Duration duration;

  const AuraRemoteTrack({
    required this.title,
    required this.artist,
    this.album = '',
    this.artworkUrl = '',
    this.videoId = '',
    this.duration = Duration.zero,
  });

  factory AuraRemoteTrack.fromJson(Map<String, dynamic> json) {
    final durMs = (json['durationMs'] as num?)?.toInt() ?? 0;
    return AuraRemoteTrack(
      title: json['title'] as String? ?? 'Unknown Title',
      artist: json['artist'] as String? ?? 'Unknown Artist',
      album: json['album'] as String? ?? '',
      artworkUrl: json['artworkUrl'] as String? ?? '',
      videoId: json['videoId'] as String? ?? '',
      duration: Duration(milliseconds: durMs),
    );
  }

  PlayableTrack toPlayableTrack() {
    return PlayableTrack(
      title: title,
      artist: artist,
      album: album,
      artworkUrl: artworkUrl,
      videoId: videoId,
      duration: duration,
    );
  }
}

/// Live snapshot of the Aura Connect mesh state.
@immutable
class AuraConnectState {
  final List<AuraConnectDevice> discoveredDevices;
  final AuraConnectDevice? activeDevice;
  final bool isRemoteActive;
  final bool isPlaying;
  final Duration position;
  final Duration duration;
  final double volume;
  final AuraRemoteTrack? currentTrack;

  const AuraConnectState({
    this.discoveredDevices = const [],
    this.activeDevice,
    this.isRemoteActive = false,
    this.isPlaying = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.volume = 1.0,
    this.currentTrack,
  });

  AuraConnectState copyWith({
    List<AuraConnectDevice>? discoveredDevices,
    AuraConnectDevice? activeDevice,
    bool? isRemoteActive,
    bool? isPlaying,
    Duration? position,
    Duration? duration,
    double? volume,
    AuraRemoteTrack? currentTrack,
    bool clearActiveDevice = false,
    bool clearTrack = false,
  }) {
    return AuraConnectState(
      discoveredDevices: discoveredDevices ?? this.discoveredDevices,
      activeDevice:
          clearActiveDevice ? null : (activeDevice ?? this.activeDevice),
      isRemoteActive: isRemoteActive ?? this.isRemoteActive,
      isPlaying: isPlaying ?? this.isPlaying,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      volume: volume ?? this.volume,
      currentTrack: clearTrack ? null : (currentTrack ?? this.currentTrack),
    );
  }
}

final auraConnectProvider =
    StateNotifierProvider<AuraConnectNotifier, AuraConnectState>((ref) {
  final notifier = AuraConnectNotifier(ref);
  ref.onDispose(() => notifier.dispose());
  return notifier;
});

class AuraConnectNotifier extends StateNotifier<AuraConnectState> {
  static const int connectUdpPort = 8766;
  static const int defaultHttpPort = 8765;
  static const int _maxHandoffQueueItems = 100;

  final Ref _ref;
  RawDatagramSocket? _udpSocket;
  HttpServer? _httpServer;
  int _httpPort = defaultHttpPort;
  Timer? _discoveryTimer;
  Timer? _pollTimer;
  Timer? _tickerTimer;
  final HttpClient _httpClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 3);
  late final String _desktopId =
      'desktop-${Platform.localHostname.toLowerCase()}';
  late final String _desktopName =
      Platform.localHostname.isNotEmpty ? Platform.localHostname : 'Aura Desktop';

  AuraConnectNotifier(this._ref) : super(const AuraConnectState()) {
    _startHttpServer();
    _initDiscovery();
  }

  Future<void> _startHttpServer() async {
    try {
      _httpServer =
          await HttpServer.bind(InternetAddress.anyIPv4, defaultHttpPort);
      _httpPort = _httpServer!.port;
    } catch (_) {
      try {
        _httpServer = await HttpServer.bind(InternetAddress.anyIPv4, 0);
        _httpPort = _httpServer!.port;
      } catch (e) {
        debugPrint('[AuraConnect] HTTP server bind failed: $e');
        return;
      }
    }

    _httpServer!.listen((HttpRequest req) async {
      req.response.headers.set('Access-Control-Allow-Origin', '*');
      req.response.headers
          .set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');
      req.response.headers
          .set('Access-Control-Allow-Headers', 'Content-Type, Authorization');

      if (req.method == 'OPTIONS') {
        req.response.statusCode = HttpStatus.ok;
        await req.response.close();
        return;
      }

      if (req.uri.path == '/aura-connect/state' && req.method == 'GET') {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(_buildLocalStateJson(includeQueue: true)));
        await req.response.close();
        return;
      }

      if (req.uri.path == '/aura-connect/action' &&
          (req.method == 'POST' || req.method == 'GET')) {
        final rawBody = await utf8.decoder.bind(req).join();
        Map<String, dynamic> bodyJson = const {};
        if (rawBody.trim().isNotEmpty) {
          try {
            bodyJson = jsonDecode(rawBody) as Map<String, dynamic>;
          } catch (_) {}
        }
        final action =
            (bodyJson['action'] as String?) ?? req.uri.queryParameters['action'] ?? '';
        await _handleIncomingAction(action, bodyJson, req.uri.queryParameters);
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.contentType = ContentType.json;
        req.response
            .write(jsonEncode({'status': 'accepted', 'action': action}));
        await req.response.close();
        return;
      }

      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });
  }

  Future<void> _handleIncomingAction(
    String action,
    Map<String, dynamic> body,
    Map<String, String> query,
  ) async {
    final playerNotifier = _ref.read(playbackServiceProvider.notifier);
    final playerState = _ref.read(playbackServiceProvider);
    switch (action) {
      case 'play':
        if (!playerState.isPlaying) await playerNotifier.toggle();
        break;
      case 'pause':
        if (playerState.isPlaying) await playerNotifier.pause();
        break;
      case 'toggle':
        await playerNotifier.toggle();
        break;
      case 'seek':
        final posMs = (body['positionMs'] as num?)?.toInt() ??
            int.tryParse(query['positionMs'] ?? '') ??
            0;
        await playerNotifier.seek(Duration(milliseconds: posMs));
        break;
      case 'skip_next':
      case 'next':
        await playerNotifier.next();
        break;
      case 'skip_previous':
      case 'previous':
        await playerNotifier.previous();
        break;
      case 'handoff_queue':
        final rawTracks = body['tracks'] as List<dynamic>? ?? const [];
        final tracks = rawTracks
            .whereType<Map<String, dynamic>>()
            .map((t) => AuraRemoteTrack.fromJson(t).toPlayableTrack())
            .where((t) => t.title.isNotEmpty)
            .toList();
        if (tracks.isEmpty) break;
        final startIndex =
            ((body['currentIndex'] as num?)?.toInt() ?? 0).clamp(0, tracks.length - 1);
        final posMs = ((body['positionMs'] as num?)?.toInt() ?? 0).clamp(0, 1 << 30);
        final autoPlay = body['isPlaying'] as bool? ?? true;
        final sourceLabel =
            (body['sourceLabel'] as String?)?.trim().isNotEmpty == true
                ? body['sourceLabel'] as String
                : 'Aura Connect';

        state = state.copyWith(isRemoteActive: false);
        await playerNotifier.playQueue(tracks, startIndex,
            sourceLabel: sourceLabel);
        if (posMs > 500) {
          await playerNotifier.seek(Duration(milliseconds: posMs));
        }
        if (!autoPlay) {
          await playerNotifier.pause();
        }
        break;
    }
  }

  Map<String, dynamic> _buildLocalStateJson({required bool includeQueue}) {
    final local = _ref.read(playbackServiceProvider);
    final current = local.current;
    final rawQueue = local.queue.isNotEmpty
        ? local.queue
        : (current != null ? [current] : const <PlayableTrack>[]);
    final (windowed, relativeIdx) =
        _sliceQueueWindow(rawQueue, local.currentIndex);

    Map<String, dynamic> encodeTrack(PlayableTrack t, [Duration? fallbackDur]) =>
        {
          'title': t.title,
          'artist': t.artist,
          'album': t.album,
          'artworkUrl': t.artworkUrl,
          'videoId': t.videoId,
          'durationMs': (t.duration > Duration.zero
                  ? t.duration
                  : (fallbackDur ?? Duration.zero))
              .inMilliseconds,
        };

    return {
      'type': 'aura_state',
      'status': 'ok',
      'device': {
        'id': _desktopId,
        'name': _desktopName,
        'type': 'desktop',
        'outputRoute': 'PC Speakers',
        'httpPort': _httpPort,
      },
      'playback': {
        'isPlaying': local.isPlaying,
        'positionMs': local.position.inMilliseconds,
        'durationMs': local.duration.inMilliseconds,
        'volume': local.volume,
        'track': current != null ? encodeTrack(current, local.duration) : null,
        if (includeQueue) ...{
          'currentIndex': relativeIdx,
          'queue': windowed.map((t) => encodeTrack(t)).toList(),
        },
      },
    };
  }

  (List<PlayableTrack>, int) _sliceQueueWindow(
      List<PlayableTrack> queue, int currentIndex) {
    if (queue.isEmpty) return (const [], 0);
    final clamped = currentIndex.clamp(0, queue.length - 1);
    if (queue.length <= _maxHandoffQueueItems) return (queue, clamped);
    const half = _maxHandoffQueueItems ~/ 2;
    final start =
        (clamped - half).clamp(0, queue.length - _maxHandoffQueueItems);
    final end = (start + _maxHandoffQueueItems).clamp(0, queue.length);
    return (queue.sublist(start, end), clamped - start);
  }

  void _initDiscovery() async {
    try {
      try {
        _udpSocket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          connectUdpPort,
          reuseAddress: true,
        );
      } catch (_) {
        _udpSocket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      }
      _udpSocket?.broadcastEnabled = true;
      _udpSocket?.listen((RawSocketEvent event) {
        if (event == RawSocketEvent.read) {
          final datagram = _udpSocket?.receive();
          if (datagram != null) {
            _handleDatagram(datagram);
          }
        }
      });

      _sendDiscoveryPing();
      _discoveryTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        _sendDiscoveryPing();
        _sendLocalPresenceBeacon();
        _pruneStaleDevices();
      });

      _tickerTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (state.isRemoteActive && state.isPlaying) {
          final nextPos = state.position + const Duration(seconds: 1);
          if (state.duration > Duration.zero && nextPos <= state.duration) {
            state = state.copyWith(position: nextPos);
          }
        }
      });
    } catch (e) {
      debugPrint('[AuraConnect] UDP discovery setup failed: $e');
    }
  }

  void _sendDiscoveryPing() {
    try {
      final msg = utf8.encode(jsonEncode({
        'type': 'aura_discover',
        'deviceId': _desktopId,
        'deviceName': _desktopName,
        'deviceType': 'desktop',
        'httpPort': _httpPort,
        'clientTime': DateTime.now().millisecondsSinceEpoch,
      }));
      _udpSocket?.send(msg, InternetAddress('255.255.255.255'), connectUdpPort);
    } catch (_) {}
  }

  void _sendLocalPresenceBeacon() {
    try {
      final msg = utf8.encode(
          jsonEncode(_buildLocalStateJson(includeQueue: false)));
      _udpSocket?.send(msg, InternetAddress('255.255.255.255'), connectUdpPort);
    } catch (_) {}
  }

  void _handleDatagram(Datagram datagram) {
    try {
      final text = utf8.decode(datagram.data).trim();
      if (!text.startsWith('{')) return;
      final json = jsonDecode(text) as Map<String, dynamic>;
      final type = json['type'] as String? ?? '';

      if (type == 'aura_discover' || type == 'aura_ping') {
        final senderId = json['deviceId'] as String? ?? '';
        if (senderId == _desktopId) return;
        final replyBytes = utf8.encode(
            jsonEncode(_buildLocalStateJson(includeQueue: false)));
        _udpSocket?.send(replyBytes, datagram.address, datagram.port);
        return;
      }

      if (type == 'aura_presence' || type == 'aura_state') {
        final devJson = json['device'] as Map<String, dynamic>?;
        final devId = devJson?['id'] as String? ??
            json['deviceId'] as String? ??
            'unknown-device';
        if (devId == _desktopId) return;

        final devName = devJson?['name'] as String? ??
            json['deviceName'] as String? ??
            'Aura Device';
        final devType = devJson?['type'] as String? ??
            json['deviceType'] as String? ??
            'phone';
        final outputRoute = devJson?['outputRoute'] as String? ??
            json['outputRoute'] as String? ??
            'Speaker';
        final port = (devJson?['httpPort'] as num?)?.toInt() ??
            (json['httpPort'] as num?)?.toInt() ??
            defaultHttpPort;
        final senderIp = datagram.address.address;

        final device = AuraConnectDevice(
          id: devId,
          name: devName,
          type: devType,
          outputRoute: outputRoute,
          ip: senderIp,
          port: port,
          lastSeen: DateTime.now(),
        );

        _upsertDevice(device);

        final playback = json['playback'] as Map<String, dynamic>?;
        final isPlaying = playback?['isPlaying'] as bool? ??
            json['isPlaying'] as bool? ??
            false;
        final trackObj = playback?['track'] as Map<String, dynamic>?;
        final hasTrack = trackObj != null;

        if (playback != null &&
            (state.activeDevice?.id == device.id ||
                state.activeDevice == null)) {
          final posMs = (playback['positionMs'] as num?)?.toInt() ?? 0;
          final durMs = (playback['durationMs'] as num?)?.toInt() ?? 0;
          final vol = (playback['volume'] as num?)?.toDouble() ?? 1.0;
          final track =
              trackObj != null ? AuraRemoteTrack.fromJson(trackObj) : null;

          if (hasTrack || isPlaying) {
            state = state.copyWith(
              activeDevice: device,
              isRemoteActive: true,
              isPlaying: isPlaying,
              position: Duration(milliseconds: posMs),
              duration: Duration(milliseconds: durMs),
              volume: vol,
              currentTrack: track,
              clearTrack: track == null,
            );
          }
        }

        if (isPlaying || (hasTrack && state.activeDevice == null)) {
          _setActiveDevice(device, autoSwitch: true);
        }
      }
    } catch (e) {
      debugPrint('[AuraConnect] Error parsing datagram: $e');
    }
  }

  void _upsertDevice(AuraConnectDevice device) {
    final list = List<AuraConnectDevice>.from(state.discoveredDevices);
    final idx = list.indexWhere((d) => d.id == device.id || d.ip == device.ip);
    if (idx >= 0) {
      list[idx] = device;
    } else {
      list.add(device);
    }
    state = state.copyWith(discoveredDevices: list);
  }

  void _pruneStaleDevices() {
    final now = DateTime.now();
    final fresh = state.discoveredDevices.where((d) {
      return now.difference(d.lastSeen) < const Duration(seconds: 15);
    }).toList();

    if (fresh.length != state.discoveredDevices.length) {
      final activeStale = state.activeDevice != null &&
          !fresh.any((d) => d.id == state.activeDevice!.id);
      state = state.copyWith(
        discoveredDevices: fresh,
        clearActiveDevice: activeStale,
        isRemoteActive: activeStale ? false : state.isRemoteActive,
      );
    }
  }

  void _setActiveDevice(AuraConnectDevice device, {bool autoSwitch = false}) {
    state = state.copyWith(
      activeDevice: device,
      isRemoteActive: autoSwitch ? true : state.isRemoteActive,
    );
    _startPolling(device);
  }

  void _startPolling(AuraConnectDevice device) {
    _pollTimer?.cancel();
    _pollDeviceState(device);
    _pollTimer = Timer.periodic(const Duration(milliseconds: 1200), (_) {
      _pollDeviceState(device);
    });
  }

  Future<Map<String, dynamic>?> _fetchDeviceStateJson(
      AuraConnectDevice device) async {
    try {
      final uri =
          Uri.parse('http://${device.ip}:${device.port}/aura-connect/state');
      final req = await _httpClient.getUrl(uri);
      final resp = await req.close();
      if (resp.statusCode != 200) return null;
      final body = await resp.transform(utf8.decoder).join();
      return jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  Future<void> _pollDeviceState(AuraConnectDevice device) async {
    try {
      final json = await _fetchDeviceStateJson(device);
      if (json == null) return;

      final devObj = json['device'] as Map<String, dynamic>?;
      final playback = json['playback'] as Map<String, dynamic>?;
      if (playback == null) return;

      final isPlaying = playback['isPlaying'] as bool? ?? false;
      final posMs = (playback['positionMs'] as num?)?.toInt() ?? 0;
      final durMs = (playback['durationMs'] as num?)?.toInt() ?? 0;
      final vol = (playback['volume'] as num?)?.toDouble() ?? 1.0;
      final trackObj = playback['track'] as Map<String, dynamic>?;

      AuraRemoteTrack? track;
      if (trackObj != null) {
        track = AuraRemoteTrack.fromJson(trackObj);
      }

      final updatedDevice = device.copyWith(
        outputRoute: devObj?['outputRoute'] as String? ?? device.outputRoute,
        lastSeen: DateTime.now(),
      );

      _upsertDevice(updatedDevice);

      state = state.copyWith(
        activeDevice: updatedDevice,
        isPlaying: isPlaying,
        position: Duration(milliseconds: posMs),
        duration: Duration(milliseconds: durMs),
        volume: vol,
        currentTrack: track,
        clearTrack: track == null,
      );
    } catch (_) {}
  }

  Future<void> _postAction(Map<String, dynamic> actionData,
      {AuraConnectDevice? targetDevice}) async {
    final dev = targetDevice ?? state.activeDevice;
    if (dev == null) return;
    try {
      final action = actionData['action'] as String? ?? '';
      final queryParams = <String, String>{};
      if (action.isNotEmpty) queryParams['action'] = action;
      if (actionData.containsKey('positionMs')) {
        queryParams['positionMs'] = actionData['positionMs'].toString();
      }
      if (actionData.containsKey('value')) {
        queryParams['value'] = actionData['value'].toString();
      }
      if (action == 'play_track' && actionData['track'] is Map) {
        final t = actionData['track'] as Map;
        if (t['title'] != null) queryParams['title'] = t['title'].toString();
        if (t['artist'] != null) queryParams['artist'] = t['artist'].toString();
        if (t['videoId'] != null && t['videoId'].toString().isNotEmpty) {
          queryParams['videoId'] = t['videoId'].toString();
        }
      }

      final uri = Uri.http(
        '${dev.ip}:${dev.port}',
        '/aura-connect/action',
        queryParams.isNotEmpty ? queryParams : null,
      );
      final bodyBytes = utf8.encode(jsonEncode(actionData));
      final req = await _httpClient.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.contentLength = bodyBytes.length;
      req.add(bodyBytes);
      final resp = await req.close();
      await resp.drain();
      _pollDeviceState(dev);
    } catch (e) {
      debugPrint('[AuraConnect] Action failed: $e');
    }
  }

  void play() {
    state = state.copyWith(isPlaying: true);
    _postAction({'action': 'play'});
  }

  void pause() {
    state = state.copyWith(isPlaying: false);
    _postAction({'action': 'pause'});
  }

  void togglePlayPause() {
    if (state.isPlaying) {
      pause();
    } else {
      play();
    }
  }

  void seek(Duration position) {
    state = state.copyWith(position: position);
    _postAction({
      'action': 'seek',
      'positionMs': position.inMilliseconds,
    });
  }

  void next() {
    _postAction({'action': 'skip_next'});
  }

  void previous() {
    _postAction({'action': 'skip_previous'});
  }

  void setVolume(double fraction) {
    state = state.copyWith(volume: fraction.clamp(0.0, 1.0));
    _postAction({
      'action': 'volume',
      'value': fraction.clamp(0.0, 1.0),
    });
  }

  void playTrack({
    required String title,
    required String artist,
    String album = '',
    String artworkUrl = '',
    String videoId = '',
    Duration? duration,
  }) {
    state = state.copyWith(
      isRemoteActive: true,
      isPlaying: true,
      currentTrack: AuraRemoteTrack(
        title: title,
        artist: artist,
        album: album,
        artworkUrl: artworkUrl,
        videoId: videoId,
        duration: duration ?? Duration.zero,
      ),
      position: Duration.zero,
      duration: duration ?? Duration.zero,
    );
    _postAction({
      'action': 'play_track',
      'track': {
        'title': title,
        'artist': artist,
        'album': album,
        'artworkUrl': artworkUrl,
        'videoId': videoId,
        'durationMs': duration?.inMilliseconds ?? 0,
      },
    });
  }

  /// Pulls the remote phone's current queue, track, and position onto this PC and pauses the phone.
  Future<void> switchToLocal() async {
    final dev = state.activeDevice;
    state = state.copyWith(isRemoteActive: false);
    if (dev == null) return;

    final json = await _fetchDeviceStateJson(dev);
    final playback = json?['playback'] as Map<String, dynamic>?;
    if (playback == null) return;

    final rawQueue = playback['queue'] as List<dynamic>? ?? const [];
    final tracks = rawQueue
        .whereType<Map<String, dynamic>>()
        .map((t) => AuraRemoteTrack.fromJson(t).toPlayableTrack())
        .where((t) => t.title.isNotEmpty)
        .toList();
    final fallbackTrack = playback['track'] is Map<String, dynamic>
        ? AuraRemoteTrack.fromJson(playback['track'] as Map<String, dynamic>)
            .toPlayableTrack()
        : state.currentTrack?.toPlayableTrack();
    final queue = tracks.isNotEmpty
        ? tracks
        : (fallbackTrack != null ? [fallbackTrack] : const <PlayableTrack>[]);
    if (queue.isEmpty) return;

    final startIndex =
        ((playback['currentIndex'] as num?)?.toInt() ?? 0).clamp(0, queue.length - 1);
    final posMs = (playback['positionMs'] as num?)?.toInt() ??
        state.position.inMilliseconds;
    final wasPlaying = playback['isPlaying'] as bool? ?? state.isPlaying;

    await _postAction({'action': 'pause'}, targetDevice: dev);
    final playerNotifier = _ref.read(playbackServiceProvider.notifier);
    await playerNotifier.playQueue(queue, startIndex,
        sourceLabel: 'Handoff from ${dev.name}');
    if (posMs > 500) {
      await playerNotifier.seek(Duration(milliseconds: posMs));
    }
    if (!wasPlaying) {
      await playerNotifier.pause();
    }
  }

  /// Hands off Desktop's current queue, track, and position to [device] and pauses local playback.
  Future<void> handoffToRemote(AuraConnectDevice device) async {
    final local = _ref.read(playbackServiceProvider);
    final current = local.current;
    final rawQueue = local.queue.isNotEmpty
        ? local.queue
        : (current != null ? [current] : const <PlayableTrack>[]);
    if (rawQueue.isEmpty) return;

    final (windowed, relativeIdx) =
        _sliceQueueWindow(rawQueue, local.currentIndex);
    final posMs = local.position.inMilliseconds;
    final wasPlaying = local.isPlaying;

    await _postAction(
      {
        'action': 'handoff_queue',
        'currentIndex': relativeIdx,
        'positionMs': posMs,
        'isPlaying': wasPlaying,
        'sourceLabel': 'Handoff from $_desktopName',
        'tracks': windowed
            .map((t) => {
                  'title': t.title,
                  'artist': t.artist,
                  'album': t.album,
                  'artworkUrl': t.artworkUrl,
                  'videoId': t.videoId,
                  'durationMs': t.duration.inMilliseconds,
                })
            .toList(),
      },
      targetDevice: device,
    );

    if (wasPlaying) {
      await _ref.read(playbackServiceProvider.notifier).pause();
    }
    _setActiveDevice(device, autoSwitch: true);
  }

  /// Resume remote control of phone.
  void switchToRemote() {
    if (state.activeDevice != null) {
      state = state.copyWith(isRemoteActive: true);
    }
  }

  @override
  void dispose() {
    _discoveryTimer?.cancel();
    _pollTimer?.cancel();
    _tickerTimer?.cancel();
    _udpSocket?.close();
    _httpServer?.close(force: true);
    _httpClient.close(force: true);
    super.dispose();
  }
}
